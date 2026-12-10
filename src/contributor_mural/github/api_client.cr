require "http/client"
require "json"
require "uri"

module ContributorMural
  class ApiError < Exception
  end

  # Server-side failures worth another attempt; carries the same message the
  # caller would otherwise see, plus the delay the server named if it named one.
  private class RetryableApiError < ApiError
    getter retry_after : Time::Span?

    def initialize(message : String, @retry_after : Time::Span? = nil)
      super(message)
    end
  end

  # Seam for GitHub-backed user sources so specs can inject a fake.
  abstract class GitHubSource
    abstract def contributors(repo : String) : Array(ResolvedUser)
    abstract def members(org : String) : Array(ResolvedUser)
    abstract def stargazers(repo : String) : Array(ResolvedUser)
    abstract def sponsors(login : String) : Array(ResolvedUser)

    # Anything the source needs said in the log once the fetching is over.
    #
    # Collected rather than printed, because the four sources are fetched
    # concurrently: `Annotations` ends in an `IO#puts`, which is a write of the
    # message and then a write of the newline, and a flush between the two
    # hands the fiber over — splicing one workflow command into another, which
    # GitHub then parses as neither. Ordering would be a lottery besides.
    def notices : Array(String)
      [] of String
    end
  end

  # Fetches users from the GitHub REST and GraphQL APIs. Contribution counts
  # and sponsor tier amounts become user weights.
  class GitHubApi < GitHubSource
    PER_PAGE      = 100
    MAX_ATTEMPTS  =   3
    MAX_REDIRECTS =   5

    # How many pages of one collection may be in flight together. Enough that a
    # thousand stargazers stop being ten round trips in a row, low enough to
    # stay clear of the secondary rate limit that punishes bursts.
    PAGE_WINDOW = 4

    # A secondary rate limit names its own delay — GitHub's guidance is at least
    # a minute — and that is waited out; anything longer than this is better
    # spent failing with a message someone can act on.
    MAX_RETRY_AFTER = 60.seconds

    # GitHub's own ceiling on the contributors endpoint, which it applies by
    # answering with a full list rather than with an error. A repository past
    # it simply stops having contributors as far as this API is concerned, so
    # a list that ends on exactly this number is the only signal there is.
    CONTRIBUTOR_CEILING = 500

    # Notices are ranked by the section that raised them rather than by which
    # fiber reached the end first, so two runs of one config read alike.
    SECTIONS = %w[contributors members stargazers sponsors]

    def initialize(@token : String? = nil, @config : Config = Config.empty,
                   @api_base : String = "https://api.github.com",
                   @backoff_base : Time::Span = 1.second,
                   pool : HTTPPool? = nil)
      # A pool handed in belongs to the caller and outlives this client; one
      # built here does not, and has to be given back — see `#close`.
      @owns_pool = pool.nil?
      @pool = pool || HTTPPool.new
      # Appended to from the source fibers, which is safe as it stands: nothing
      # in `Array#<<` yields, so no two of them can be inside it at once.
      @notes = [] of {Int32, String}
    end

    def notices : Array(String)
      @notes.sort.map { |(_rank, message)| message }
    end

    private def note(section : String, message : String) : Nil
      @notes << {SECTIONS.index(section) || SECTIONS.size, message}
    end

    # How many more items the caller can still use, plus one.
    #
    # The plus one is what makes `capped` honest. Truncation is only claimed
    # once an item is seen *past* the cap, and a `max` that lands exactly on a
    # page boundary — the default 100 is exactly one page — would otherwise
    # stop the walk with that item unfetched and the question unanswerable.
    # It costs one extra page, only for a source that really did fill up.
    private def room(max : Int32, taken : Int32) : Int32
      max + 1 - taken
    end

    # Hands back the connections this client opened. A no-op when the pool was
    # handed in, since closing it would hang up on its other users.
    def close : Nil
      @pool.close if @owns_pool
    end

    def contributors(repo : String) : Array(ResolvedUser)
      options = @config.contributors || ContributorsConfig.new
      path = repo_path(repo, "contributors")

      users = [] of ResolvedUser
      offered = 0
      each_page("/repos/#{path}/contributors#{options.include_anonymous? ? "?anon=1" : ""}",
        "repository #{repo}", ContributorDTO, wanted: -> { room(options.max, users.size) }) do |dto|
        offered += 1
        next unless user = contributor_to_user(dto, repo, options)
        return capped("contributors", users, options.max) if users.size >= options.max
        users << user
      end
      # Counted before the bot filter, because the ceiling is GitHub's and it
      # applies to the list it sends, not to the one we keep. `anon=1` mixes a
      # second, uncapped list into the same walk, so the signature is only
      # legible without it.
      if offered == CONTRIBUTOR_CEILING && !options.include_anonymous?
        note("contributors",
          "contributors: GitHub's contributors API returns at most #{CONTRIBUTOR_CEILING} " \
          "people for #{repo}, so anyone past that cannot be fetched from it whatever `max` says")
      end
      users
    end

    def members(org : String) : Array(ResolvedUser)
      options = @config.members
      return [] of ResolvedUser unless options

      users = [] of ResolvedUser
      each_page("/orgs/#{org_path(org)}/members", "organization #{org}", AccountDTO,
        wanted: -> { room(options.max, users.size) }) do |dto|
        return capped("members", users, options.max) if users.size >= options.max
        users << account_to_user(dto, options)
      end
      users
    end

    def stargazers(repo : String) : Array(ResolvedUser)
      options = @config.stargazers
      return [] of ResolvedUser unless options
      path = repo_path(repo, "stargazers")

      users = [] of ResolvedUser
      each_page("/repos/#{path}/stargazers", "repository #{repo}", AccountDTO,
        wanted: -> { room(options.max, users.size) }) do |dto|
        return capped("stargazers", users, options.max) if users.size >= options.max
        users << account_to_user(dto, options)
      end
      users
    end

    def sponsors(login : String) : Array(ResolvedUser)
      options = @config.sponsors
      return [] of ResolvedUser unless options
      if @token.nil? || @token.try(&.empty?)
        raise ApiError.new("fetching sponsors requires a `token` (GraphQL API)")
      end

      users = [] of ResolvedUser
      cursor = nil.as(String?)
      loop do
        connection = sponsors_page(login, Math.min(PER_PAGE, options.max), cursor)
        connection["nodes"].as_a.each do |node|
          next unless user = sponsor_from(node, options)
          return capped("sponsors", users, options.max) if users.size >= options.max
          users << user
        end
        break unless connection.dig?("pageInfo", "hasNextPage").try(&.as_bool?)
        next_cursor = connection.dig?("pageInfo", "endCursor").try(&.as_s?)
        # Without a fresh cursor the same page would be requested forever.
        break if next_cursor.nil? || next_cursor == cursor
        cursor = next_cursor
      end
      users
    end

    # `max` is the one way a source leaves people out with nothing going wrong:
    # every request succeeded, the wall is just shorter than the crowd. Nothing
    # downstream can tell that apart from a repository that really does have
    # this many people, so the symptom — someone who contributed and is not on
    # the wall — reads as a bug in the fetch rather than as a number to raise.
    #
    # A notice rather than a warning: stopping at the number that was asked for
    # is correct behaviour, and a wall deliberately capped at 60 faces must not
    # light up the workflow summary on every run.
    #
    # Only ever said with someone actually past the cap in hand — a source
    # holding exactly `max` people has left nobody out, and telling its owner
    # to raise a number that is not cutting anything is worse than silence.
    private def capped(section : String, users : Array(ResolvedUser), max : Int32) : Array(ResolvedUser)
      note(section, "#{section}: stopped at `max: #{max}` — anyone past that is " \
                    "not in the mural (raise `max` to include more)")
      users
    end

    # A private or deleted sponsor comes back as an explicit null entity.
    private def sponsor_from(node : JSON::Any, options : SponsorsConfig) : ResolvedUser?
      entity = node["sponsorEntity"]?.try(&.as_h?)
      return unless entity
      sponsor_login = entity["login"]?.try(&.as_s?)
      return unless sponsor_login

      monthly = node.dig?("tier", "monthlyPriceInDollars").try(&.as_i?) || 1
      ResolvedUser.new(
        login: sponsor_login,
        name: entity["name"]?.try(&.as_s?) || sponsor_login,
        link: entity["url"]?.try(&.as_s?) || "https://github.com/#{sponsor_login}",
        avatar_url: entity["avatarUrl"]?.try(&.as_s?),
        weight: options.weight || Math.max(monthly, 1),
        role: options.role,
        group: options.group,
      )
    end

    SPONSORS_QUERY = <<-GRAPHQL
      query($login: String!, $first: Int!, $after: String) {
        repositoryOwner(login: $login) {
          ... on User {
            sponsorshipsAsMaintainer(first: $first, after: $after, activeOnly: true) {
              pageInfo { hasNextPage endCursor }
              nodes {
                tier { monthlyPriceInDollars }
                sponsorEntity {
                  ... on User { login name avatarUrl url }
                  ... on Organization { login name avatarUrl url }
                }
              }
            }
          }
          ... on Organization {
            sponsorshipsAsMaintainer(first: $first, after: $after, activeOnly: true) {
              pageInfo { hasNextPage endCursor }
              nodes {
                tier { monthlyPriceInDollars }
                sponsorEntity {
                  ... on User { login name avatarUrl url }
                  ... on Organization { login name avatarUrl url }
                }
              }
            }
          }
        }
      }
      GRAPHQL

    private struct ContributorDTO
      include JSON::Serializable

      getter login : String? = nil
      getter avatar_url : String? = nil
      getter html_url : String? = nil
      getter contributions : Int32 = 0
      getter type : String = "User"
      getter name : String? = nil
      getter email : String? = nil
    end

    private struct AccountDTO
      include JSON::Serializable

      getter login : String
      getter avatar_url : String? = nil
      getter html_url : String? = nil
    end

    # The owner/name pair as it may be pasted into a request path.
    #
    # A `repo` reaches here either from the config or from GITHUB_REPOSITORY,
    # so it is checked here rather than only at config load. It has to be
    # checked before it is pasted, not after: `owner/repo?per_page=1` sent the
    # request to `/repos/owner/repo` with everything after it — including this
    # client's own pagination — folded into a query string, and the array
    # walker then met a JSON object and blamed GitHub for an unexpected
    # response. `owner/..` reached whatever `/repos/` resolves to.
    private def repo_path(repo : String, section : String) : String
      owner, slash, name = repo.partition('/')
      if slash.empty? || !ContributorMural.path_segment?(owner) ||
         !ContributorMural.path_segment?(name)
        raise ApiError.new("#{section} `repo` must look like owner/name, got: #{repo.inspect}")
      end
      "#{URI.encode_path_segment(owner)}/#{URI.encode_path_segment(name)}"
    end

    private def org_path(org : String) : String
      unless ContributorMural.path_segment?(org)
        raise ApiError.new("members `org` must be a plain organization name, got: #{org.inspect}")
      end
      URI.encode_path_segment(org)
    end

    # Walks a paginated collection, yielding every item in order.
    #
    # Page 1 comes back with a `Link` header naming the last page, which turns
    # the rest of the walk from "request, wait, decide, repeat" into a few
    # bounded fan-outs — a thousand stargazers used to be ten round trips in
    # series. Without a `Link` header there is nothing to plan from, so that
    # path stays sequential.
    #
    # `wanted` reports how many more items the caller can still use, and is what
    # keeps the fan-out from outrunning the config. Fetching a window is a bet
    # placed before any of it is read, so a `max` two pages past the last one
    # already in hand used to cost four requests and throw two away — against a
    # quota of 60 an hour without a token, that is the difference between a run
    # that finishes and one that does not. The estimate is deliberately an upper
    # bound: a filtered-out bot means a page yields fewer items than it holds,
    # and a window that comes up short simply goes round again.
    private def each_page(path : String, context : String, dto : T.class,
                          wanted : Proc(Int32)? = nil, & : T ->) : Nil forall T
      separator = path.includes?('?') ? '&' : '?'
      page_url = ->(page : Int32) do
        "#{@api_base}#{path}#{separator}per_page=#{PER_PAGE}&page=#{page}"
      end

      response = get_response(page_url.call(1), context)
      first = parse_page(response.body, context, dto)
      return unless first
      first.each { |item| yield item }
      return if first.size < PER_PAGE

      last = last_page(response)
      page = 2
      while last.nil? || page <= last
        window = last ? Math.min(window_size(wanted), last - page + 1) : 1
        return if window < 1
        bodies = Concurrent.map((page...page + window).to_a, PAGE_WINDOW) do |number|
          get_response(page_url.call(number), context).body
        end
        bodies.each do |body|
          batch = parse_page(body, context, dto)
          return unless batch
          batch.each { |item| yield item }
          return if batch.size < PER_PAGE
        end
        page += window
      end
    end

    # Pages to request together: the full window unless the caller has said it
    # needs fewer items than that many pages could hold.
    private def window_size(wanted : Proc(Int32)?) : Int32
      return PAGE_WINDOW unless wanted
      still = wanted.call
      return 0 if still <= 0
      Math.min(PAGE_WINDOW, (still + PER_PAGE - 1) // PER_PAGE)
    end

    # `nil` means the collection is over: an empty body (a 204, say) is not a
    # JSON array, and neither is a proxy's HTML error page — that one has to
    # surface as an API error rather than a raw parse exception.
    private def parse_page(body : String, context : String, dto : T.class) : Array(T)? forall T
      return if body.blank?
      begin
        Array(T).from_json(body)
      rescue ex : JSON::ParseException
        raise ApiError.new("#{context}: unexpected response from GitHub (#{ex.message})")
      end
    end

    # `Link: <https://api.github.com/...?page=7>; rel="last", <...>; rel="next"`.
    # Splitting on commas is safe for the URLs GitHub puts in here.
    private def last_page(response : HTTP::Client::Response) : Int32?
      link = response.headers["Link"]?
      return unless link
      link.split(',').each do |part|
        next unless part.includes?(%(rel="last"))
        if match = part.match(/[?&]page=(\d+)/)
          number = match[1].to_i?
          return number if number && number > 1
        end
      end
      nil
    end

    private def sponsors_page(login : String, first : Int32, cursor : String?) : JSON::Any
      payload = {
        query:     SPONSORS_QUERY,
        variables: {login: login, first: first, after: cursor},
      }.to_json
      body = with_retries("GraphQL") do
        response = @pool.post("#{@api_base}/graphql", headers: headers, body: payload)
        check_status(response, "sponsors of #{login}")
        response.body
      end
      json =
        begin
          JSON.parse(body)
        rescue ex : JSON::ParseException
          raise ApiError.new("sponsors: unexpected response from GitHub (#{ex.message})")
        end
      if errors = json["errors"]?
        first_message = errors.as_a?.try(&.first?).try(&.["message"]?).try(&.as_s?)
        raise ApiError.new("GitHub GraphQL error: #{first_message || errors.to_json}")
      end
      owner = json.dig?("data", "repositoryOwner")
      if owner.nil? || owner.raw.nil?
        raise ApiError.new("sponsors: no user or organization named #{login.inspect}")
      end
      connection = owner.dig?("sponsorshipsAsMaintainer")
      unless connection && connection["nodes"]?.try(&.as_a?)
        raise ApiError.new("sponsors: #{login} does not expose sponsorships")
      end
      connection
    end

    # The response, not just the body: page 1 of a collection carries the `Link`
    # header the pagination plan is built from.
    private def get_response(url : String, context : String) : HTTP::Client::Response
      with_retries(context) do
        get_following_redirects(url, context)
      end
    end

    private def get_following_redirects(url : String, context : String) : HTTP::Client::Response
      request_headers = headers
      (MAX_REDIRECTS + 1).times do |hop|
        response = @pool.get(url, request_headers)
        unless {301, 302, 303, 307, 308}.includes?(response.status_code)
          check_status(response, context)
          return response
        end
        break if hop == MAX_REDIRECTS

        location = response.headers["Location"]?.try(&.strip.presence) ||
                   raise ApiError.new("#{context}: GitHub API redirect without a Location header")
        url = redirect_url(url, location, context)
      end
      raise ApiError.new("#{context}: too many redirects from the GitHub API")
    end

    private def redirect_url(url : String, location : String, context : String) : String
      current = URI.parse(url)
      target = current.resolve(location)
      default_port = current.scheme == "https" ? 443 : 80
      # REST requests carry the configured token. Keep it on the API origin.
      same_origin = target.scheme == current.scheme && target.host.try(&.downcase) == current.host.try(&.downcase) &&
                    (target.port || default_port) == (current.port || default_port)
      if !same_origin || target.user || target.password
        raise ApiError.new("#{context}: refusing a GitHub API redirect to a different origin or with credentials")
      end
      target.to_s
    rescue URI::Error | ArgumentError
      raise ApiError.new("#{context}: GitHub API sent an invalid redirect URL")
    end

    private def with_retries(context : String, & : -> T) : T forall T
      attempt = 0
      loop do
        attempt += 1
        wait = nil.as(Time::Span?)
        begin
          return yield
        rescue ex : RetryableApiError
          raise ApiError.new(ex.message || "GitHub API error") if attempt >= MAX_ATTEMPTS
          wait = ex.retry_after
        rescue ex : ApiError
          raise ex
        rescue ex : Exception
          # Socket, TLS and other transport failures; only ApiError leaves
          # this method so callers have one error type to handle.
          raise ApiError.new("network error talking to GitHub (#{context}): #{ex.message}") if attempt >= MAX_ATTEMPTS
        end
        # Jitter earns its keep now that several sources and several pages are in
        # flight together: without it they back off in lockstep and hit the same
        # limit again at the same instant.
        sleep(wait || @backoff_base * (2 ** (attempt - 1)) * (1.0 + rand * 0.25))
      end
    end

    private def check_status(response : HTTP::Client::Response, context : String) : Nil
      case response.status_code
      when 200, 204
        nil
      when 401
        raise ApiError.new("#{context}: GitHub API rejected the token (401) — check the `token` input")
      when 403, 429
        # Two different failures share these codes. An exhausted hourly quota
        # will still be exhausted in a second, so it stays fatal with a message
        # that says what to do about it. A secondary (burst) limit names its own
        # delay and clears on its own — waiting it out is the whole fix.
        raise rate_limit_error(response, context) if response.headers["x-ratelimit-remaining"]? == "0"
        if wait = ContributorMural.retry_after(response, Time::Span::MAX)
          # Clamped and retried, a long delay cost the run a minute and then
          # reported a pause GitHub never asked for.
          if wait > MAX_RETRY_AFTER
            raise ApiError.new("GitHub API asked for a #{wait.total_seconds.round.to_i}s pause (#{context}) — " \
                               "longer than a run waits; try again later")
          end
          raise RetryableApiError.new(
            "GitHub API asked for a #{wait.total_seconds.round.to_i}s pause (#{context})", wait)
        end
        raise rate_limit_error(response, context)
      when 404
        raise ApiError.new("#{context}: not found or not accessible (pass a token with access?)")
      when 500..599
        # GitHub 5xx is usually transient, and the avatar fetcher already
        # retries these; keep both clients on the same policy.
        raise RetryableApiError.new("GitHub API returned #{response.status_code} for #{context}")
      else
        raise ApiError.new("GitHub API returned #{response.status_code} for #{context}")
      end
    end

    private def rate_limit_error(response : HTTP::Client::Response, context : String) : ApiError
      if response.headers["x-ratelimit-remaining"]? == "0"
        reset = response.headers["x-ratelimit-reset"]?.try(&.to_i64?)
        at = reset ? " (resets at #{Time.unix(reset).to_rfc3339})" : ""
        ApiError.new("#{context}: GitHub API rate limit exceeded#{at} — pass a `token` to raise the limit")
      else
        ApiError.new("#{context}: GitHub API denied the request (#{response.status_code})")
      end
    end

    private def contributor_to_user(dto : ContributorDTO, repo : String,
                                    options : ContributorsConfig) : ResolvedUser?
      weight = options.weight || Math.max(dto.contributions, 1)
      if login = dto.login
        return if bot?(dto) && !options.include_bots?
        ResolvedUser.new(
          login: login,
          link: dto.html_url || "https://github.com/#{login}",
          avatar_url: dto.avatar_url,
          weight: weight,
          role: options.role,
          group: options.group,
        )
      else
        return unless options.include_anonymous?
        seed = dto.name || dto.email || "anonymous"
        ResolvedUser.new(
          login: seed,
          link: "https://github.com/#{repo}/commits?author=#{URI.encode_www_form(dto.email || seed)}",
          avatar_url: "https://github.com/identicons/#{URI.encode_path_segment(seed)}.png",
          weight: weight,
          role: options.role,
          group: options.group,
          anonymous: true,
        )
      end
    end

    # Takes the whole source block rather than its fields one by one: what a
    # source asserts about its people is one thing, and passing it apart is how
    # the next default added reaches three of the four call sites.
    private def account_to_user(dto : AccountDTO, options : SourceDefaults) : ResolvedUser
      ResolvedUser.new(
        login: dto.login,
        link: dto.html_url || "https://github.com/#{dto.login}",
        avatar_url: dto.avatar_url,
        weight: options.weight || 1,
        role: options.role,
        group: options.group,
      )
    end

    private def bot?(dto : ContributorDTO) : Bool
      dto.type == "Bot" || !!dto.login.try(&.ends_with?("[bot]"))
    end

    private def headers : HTTP::Headers
      result = HTTP::Headers{
        "Accept"               => "application/vnd.github+json",
        "User-Agent"           => "contributor-mural/#{VERSION}",
        "X-GitHub-Api-Version" => "2022-11-28",
      }
      if token = @token
        result["Authorization"] = "Bearer #{token}" unless token.empty?
      end
      result
    end
  end
end
