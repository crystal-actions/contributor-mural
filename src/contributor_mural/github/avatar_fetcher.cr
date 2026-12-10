require "http/client"
require "socket"
require "uri"

module ContributorMural
  class AvatarError < Exception
    getter status : Int32?

    # What the server asked us to wait, when it said so. Carried on the error
    # because the decision to retry is made a level up from the response.
    getter retry_after : Time::Span?

    def initialize(message : String, @status : Int32? = nil, @retry_after : Time::Span? = nil)
      super(message)
    end
  end

  # The raster type a body's magic number names, or nil.
  def self.sniff_image(body : Bytes) : String?
    if body.size >= 8 && body[0, 8] == Bytes[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
      "image/png"
    elsif body.size >= 3 && body[0, 3] == Bytes[0xFF, 0xD8, 0xFF]
      "image/jpeg"
    elsif body.size >= 6 && body[0, 4] == "GIF8".to_slice
      "image/gif"
    elsif body.size >= 12 && body[0, 4] == "RIFF".to_slice && body[8, 4] == "WEBP".to_slice
      "image/webp"
    end
  end

  # Seam for avatar retrieval so specs can inject a fake.
  abstract class AvatarSource
    # Stable identity of the request, used as the cache/dedupe key.
    abstract def url_for(user : ResolvedUser, size : Int32) : String

    # Returns image bytes and content type for the avatar at `size` px.
    abstract def fetch(user : ResolvedUser, size : Int32) : {Bytes, String}
  end

  # Fetches avatars over HTTP, or straight from the workspace when
  # `avatar_url` is a plain relative path (org logos, folks without a GitHub
  # account). `HTTP::Client` does not follow redirects and
  # `github.com/<login>.png` answers with a 301, so redirects are handled here.
  class HTTPAvatarSource < AvatarSource
    MAX_REDIRECTS = 5
    MAX_ATTEMPTS  = 3
    # Avatars are small; anything larger is a misconfigured URL, and the bytes
    # end up base64-encoded inside a committed file.
    MAX_BYTES = 8 * 1024 * 1024

    # The whole body, not each read: `read_timeout` restarts on every byte, so
    # a host dripping one byte a second never tripped it.
    MAX_BODY_TIME = 60.seconds

    # Statuses worth another attempt. 429 and 408 are the reason this is a list
    # rather than `>= 500`: a throttled or timed-out request used to count as a
    # permanent failure, and the mural quietly lost that person's face — the one
    # outcome nobody notices until the picture is already committed.
    RETRYABLE_STATUSES = {408, 425, 429, 500, 502, 503, 504}

    # A server may name any delay it likes; we still have a job to finish.
    MAX_RETRY_AFTER = 30.seconds

    # Sent on every request: an unidentified client is the first thing a CDN
    # throttles, and being throttled here costs us faces.
    USER_AGENT = "contributor-mural/#{VERSION}"

    CONTENT_TYPES = {
      ".png"  => "image/png",
      ".jpg"  => "image/jpeg",
      ".jpeg" => "image/jpeg",
      ".gif"  => "image/gif",
      ".webp" => "image/webp",
      ".svg"  => "image/svg+xml",
    }

    # Both flags exist for specs, which fetch from and redirect between
    # 127.0.0.1 ports; production keeps redirects on public https only and
    # refuses to fetch from the runner's own network at all.
    # `allow_local_redirects` implies `allow_local_targets`, since a spec that
    # follows a local redirect had to reach the local server first.
    def initialize(@workspace : String = Dir.current, @backoff_base : Time::Span = 1.second,
                   @allow_local_redirects : Bool = false, pool : HTTPPool? = nil,
                   allow_local_targets : Bool? = nil)
      @allow_local_targets = allow_local_targets.nil? ? @allow_local_redirects : allow_local_targets
      # A pool handed in belongs to the caller and outlives this source; one
      # built here does not, and has to be given back — see `#close`.
      @owns_pool = pool.nil?
      @pool = pool || HTTPPool.new
      # Answered once per host: a mural of a few thousand faces asks about the
      # same two or three, and the answer involves the resolver.
      @internal_hosts = {} of String => Bool
      # Only the UA: an `Accept` narrower than the wild card would let an
      # avatar host we have never heard of answer 406 where it used to work.
      @headers = HTTP::Headers{"User-Agent" => USER_AGENT}
    end

    # Hands back the connections this source opened.
    #
    # Keep-alive means a source holds a socket open to every host it spoke to
    # until something says otherwise, and a source that built its own pool had
    # no way to say it. The connection then sat there until the garbage
    # collector happened to reach it — invisible to the action, which owns one
    # pool for the whole run and closes it, and unbounded for anything that
    # builds a source per repository in a loop.
    #
    # A no-op when the pool was handed in: closing someone else's pool hangs up
    # on whoever else is still using it.
    def close : Nil
      @pool.close if @owns_pool
    end

    def self.local_path?(avatar_url : String) : Bool
      !avatar_url.matches?(%r{\Ahttps?://}i)
    end

    def url_for(user : ResolvedUser, size : Int32) : String
      if base = user.avatar_url
        return "file:#{base}" if self.class.local_path?(base)
        separator = base.includes?('?') ? '&' : '?'
        "#{base}#{separator}s=#{size}"
      else
        "https://github.com/#{URI.encode_path_segment(user.login)}.png?size=#{size}"
      end
    end

    def fetch(user : ResolvedUser, size : Int32) : {Bytes, String}
      if (base = user.avatar_url) && self.class.local_path?(base)
        read_local(base)
      else
        get_with_retries(url_for(user, size))
      end
    end

    # Reads a workspace-relative avatar.
    private def read_local(path : String) : {Bytes, String}
      declared = CONTENT_TYPES[File.extname(path).downcase]?
      unless declared
        raise AvatarError.new("unsupported local avatar type: #{path} (use #{CONTENT_TYPES.keys.join("/")})")
      end
      body = WorkspaceFile.read(@workspace, path, MAX_BYTES)
      content_type = detect_image_type(body, declared) ||
                     raise AvatarError.new("local avatar is not an image: #{path}")
      {body, content_type}
    rescue ex : WorkspaceFile::Error
      case ex.failure
      in .missing?    then raise AvatarError.new("local avatar not found: #{path}", 404)
      in .escapes?    then raise AvatarError.new("local avatar escapes the repository: #{path}")
      in .too_large?  then raise AvatarError.new("local avatar is too large: #{path} (#{ex.message})")
      in .unreadable? then raise AvatarError.new("local avatar could not be read: #{path} (#{ex.message})")
      end
    end

    private def get_with_retries(url : String) : {Bytes, String}
      attempt = 0
      loop do
        attempt += 1
        wait = nil.as(Time::Span?)
        begin
          return get_following_redirects(url)
        rescue ex : AvatarError
          status = ex.status
          # A 404 or a refused redirect will read the same way next time.
          raise ex if status && !RETRYABLE_STATUSES.includes?(status)
          raise ex if attempt >= MAX_ATTEMPTS
          wait = ex.retry_after
        rescue ex : Exception
          # Socket, TLS, URI and MIME failures all land here; only AvatarError
          # may escape this method so the worker fiber never dies.
          raise AvatarError.new("could not fetch avatar: #{ex.message}") if attempt >= MAX_ATTEMPTS
        end
        # A throttled host tells us when to come back; guessing over the top of
        # that answer is how a run earns a longer ban.
        sleep(wait || @backoff_base * (2 ** (attempt - 1)) * (1.0 + rand * 0.25))
      end
    end

    private def get_following_redirects(url : String) : {Bytes, String}
      refuse_internal_target(url)
      # Requests, so one more than the redirects allowed between them.
      (MAX_REDIRECTS + 1).times do
        outcome = @pool.get(url, @headers) do |response|
          # Read before looking at the status. The body has to come off the
          # socket whatever it says, or the connection cannot be handed to the
          # next avatar — and it is only safe to take at all with a limit.
          body = read_capped(response.body_io, url)
          case response.status_code
          when 200
            {body, image_content_type(response, body, url)}
          when 301, 302, 303, 307, 308
            # Not retried: it reads the same way next time.
            response.headers["Location"]? ||
              raise AvatarError.new("redirect without Location from #{url}", 400)
          when 404
            raise AvatarError.new("avatar not found (404)", 404)
          else
            raise AvatarError.new("unexpected status #{response.status_code} for #{url}",
              response.status_code, ContributorMural.retry_after(response, MAX_RETRY_AFTER))
          end
        end
        return outcome unless outcome.is_a?(String)
        url = safe_redirect(url, outcome)
      end
      raise AvatarError.new("too many redirects for #{url}", 400)
    end

    # Takes at most `MAX_BYTES`, and stops the moment there is more.
    #
    # The limit used to be applied to a body already sitting in memory, which
    # means it only ever rejected the ones small enough to have fit — an
    # `avatar_url` answering with a gigabyte took the runner down with it
    # before anything got to look at the size. On a workflow that builds a
    # mural from a pull request, that address is the contributor's to pick.
    #
    # One byte over the limit is enough to know; reading it also leaves the
    # socket short of its own body, which is why this raises rather than
    # returns, and why the connection is dropped instead of pooled.
    private def read_capped(body : IO, url : String) : Bytes
      buffer = IO::Memory.new
      chunk = Bytes.new(64 * 1024)
      deadline = Time.instant + MAX_BODY_TIME
      while (read = body.read(chunk)) > 0
        buffer.write(chunk[0, read])
        if buffer.size > MAX_BYTES
          raise AvatarError.new("avatar is too large: #{url} (limit #{MAX_BYTES} bytes)", 200)
        end
        if Time.instant > deadline
          raise AvatarError.new("avatar took longer than #{MAX_BODY_TIME.total_seconds.to_i}s to download: #{url}", 408)
        end
      end
      buffer.to_slice
    end

    # The type is read off the bytes, not the header. Any 200 used to count:
    # an HTML throttle page, a JSON error or an empty body was embedded as the
    # person's face — a broken image, committed, with the kept face never
    # salvaged and `fail_on_missing` never told. Raised without a status, so a
    # transient page like that is retried.
    private def image_content_type(response : HTTP::Client::Response, body : Bytes, url : String) : String
      # The raw header: `response.content_type` parses the value and raises
      # MIME::Error on malformed input.
      declared = response.headers["Content-Type"]?.try(&.split(';').first.strip.downcase)
      detect_image_type(body, declared) ||
        raise AvatarError.new("not an image (#{declared || "no content type"}, #{body.size} bytes): #{url}")
    end

    # Only consider SVG when the file extension or HTTP header declares it.
    private def detect_image_type(body : Bytes, declared : String?) : String?
      if sniffed = ContributorMural.sniff_image(body)
        return sniffed
      end
      declared if declared == "image/svg+xml" && String.new(body).includes?("<svg")
    end

    # Redirects must stay on https and off the internal network: the response
    # body is base64-embedded into a file committed to a public repository.
    private def safe_redirect(from : String, location : String) : String
      target = URI.parse(from).resolve(location)
      return target.to_s if @allow_local_redirects
      unless target.scheme == "https"
        raise AvatarError.new("refusing non-https avatar redirect to #{target}", 400)
      end
      host = target.hostname
      raise AvatarError.new("avatar redirect without a host: #{target}", 400) unless host
      if internal_host?(host)
        raise AvatarError.new("refusing avatar redirect to internal address #{host}", 400)
      end
      target.to_s
    rescue ex : URI::Error | ArgumentError
      raise AvatarError.new("invalid avatar redirect target: #{ex.message}", 400)
    end

    # The first URL is the one nobody was vetting. `safe_redirect` only ever saw
    # the second request onward, so an `avatar_url` written straight at the
    # runner's own network — a cloud metadata endpoint, a service on the host —
    # was fetched, labelled `image/png` whatever came back, and base64-embedded
    # into a file the run then commits. On a workflow that builds a mural from a
    # pull request, the address is the contributor's to choose.
    private def refuse_internal_target(url : String) : Nil
      return if @allow_local_targets
      # `hostname`, not `host`: the latter keeps the brackets around an IPv6
      # literal, and `[::1]` is not an address any of this recognises.
      host = URI.parse(url).hostname
      # No host means nothing to reach: a workspace-relative avatar never gets
      # here, it is read off disk.
      return unless host
      return unless internal_host?(host)
      raise AvatarError.new("refusing to fetch an avatar from #{host} — " \
                            "it is an address on the runner's own network", 400)
    rescue ex : URI::Error
      raise AvatarError.new("invalid avatar URL #{url.inspect}: #{ex.message}", 400)
    end

    private def internal_host?(host : String) : Bool
      cached = @internal_hosts[host]?
      return cached unless cached.nil?
      verdict = resolves_internal?(host)
      @internal_hosts[host] = verdict
      verdict
    end

    # Judged on the addresses the name actually answers with, not on how it is
    # spelled. Testing the literal alone let a hostname pointed at an internal
    # address walk past — as did the decimal form of one, since `2130706433` is
    # not a literal to `Socket::IPAddress` but is 127.0.0.1 to the resolver.
    #
    # This raises the bar rather than sealing it: the connection resolves the
    # name again for itself, so a name that answers differently each time can
    # still get through. Closing that means connecting to an address already
    # vetted and carrying the `Host` header along by hand.
    private def resolves_internal?(host : String) : Bool
      return true if host.compare("localhost", case_insensitive: true).zero?
      if literal = (Socket::IPAddress.new(host, 0) rescue nil)
        return internal_address?(literal)
      end

      addresses =
        begin
          Socket::Addrinfo.resolve(host, 80, type: Socket::Type::STREAM)
        rescue Socket::Error
          # A name that does not resolve is not a verdict to make here; let the
          # request fail where the error can say what actually happened.
          return false
        end
      addresses.any? { |info| internal_address?(info.ip_address) }
    end

    private def internal_address?(address : Socket::IPAddress) : Bool
      address = embedded_v4(address) || address
      if octets = Socket::IPAddress.parse_v4_fields?(address.address)
        # "This network" (0/8) and shared CGNAT space (100.64/10, where one
        # cloud keeps its metadata endpoint) are not the public internet either.
        return true if octets[0] == 0 || (octets[0] == 100 && octets[1] & 0xc0 == 64)
      end
      address.loopback? || address.private? || address.link_local? || address.unspecified?
    end

    # IPv6 that carries an IPv4 address in its last 32 bits reaches that IPv4
    # host — mapped (`::ffff:0:0/96`), compatible (`::/96`) and NAT64
    # (`64:ff9b::/96`) — but the IPv6 predicates only know `::ffff:127.0.0.0/104`,
    # so `[::ffff:169.254.169.254]` walked straight past them. Read off the
    # parsed fields rather than the printed form, which is free to change.
    private def embedded_v4(address : Socket::IPAddress) : Socket::IPAddress?
      fields = Socket::IPAddress.parse_v6_fields?(address.address)
      return unless fields
      prefix = {fields[0], fields[1], fields[2], fields[3], fields[4], fields[5]}
      return unless prefix.in?({0, 0, 0, 0, 0, 0xffff}, {0, 0, 0, 0, 0, 0}, {0x64, 0xff9b, 0, 0, 0, 0})
      Socket::IPAddress.v4(fields[6] >> 8, fields[6] & 0xff, fields[7] >> 8, fields[7] & 0xff, port: 0)
    end
  end
end
