require "file_utils"
require "../spec_helper"
require "http/server"

# Avatar bodies are typed by their magic number, so every fake one carries it.
private PNG_MAGIC  = "\x89PNG\r\n\x1A\n"
private JPEG_MAGIC = "\xFF\xD8\xFF"

# Boots a throwaway local HTTP server for redirect/error behavior. No external
# network is touched.
private def with_test_server(&)
  requests = [] of String
  server = HTTP::Server.new do |context|
    path = context.request.path
    requests << path
    case path
    when "/ok.png"
      context.response.content_type = "image/jpeg"
      context.response.print "#{JPEG_MAGIC}JPEGDATA"
    when "/redirect"
      context.response.status_code = 301
      context.response.headers["Location"] = "/ok.png"
    when "/relative-redirect"
      context.response.status_code = 302
      context.response.headers["Location"] = "ok.png"
    when "/loop"
      context.response.status_code = 302
      context.response.headers["Location"] = "/loop"
    when "/bad-mime"
      context.response.headers["Content-Type"] = "@@@"
      context.response.print "#{PNG_MAGIC}DATA"
    when "/html"
      context.response.content_type = "text/html"
      context.response.print "<b>nope</b>"
    when "/redirect-internal"
      context.response.status_code = 302
      context.response.headers["Location"] = "https://127.0.0.1/secret.png"
    when "/redirect-internal-v6"
      # The bracketed form: `URI#host` keeps the brackets, so this used to be
      # read as a hostname nobody recognised and allowed straight through.
      context.response.status_code = 302
      context.response.headers["Location"] = "https://[::1]/secret.png"
    when "/missing"
      context.response.status_code = 404
    when "/flaky"
      if requests.count("/flaky") < 3
        context.response.status_code = 500
      else
        context.response.content_type = "image/png"
        context.response.print "#{PNG_MAGIC}RECOVERED"
      end
    else
      context.response.status_code = 500
    end
  end
  address = server.bind_unused_port "127.0.0.1"
  spawn { server.listen }
  begin
    yield "http://#{address}", requests
  ensure
    server.close
  end
end

# A source built without a pool builds its own, and holds a keep-alive socket
# to every host it spoke to until that pool is closed. Collected and handed
# back at the end of each example rather than left open for the whole run.
private OPENED_SOURCES = [] of ContributorMural::HTTPAvatarSource

Spec.after_each do
  OPENED_SOURCES.each(&.close)
  OPENED_SOURCES.clear
end

private def avatar_source(*args, **options) : ContributorMural::HTTPAvatarSource
  source = ContributorMural::HTTPAvatarSource.new(*args, **options)
  OPENED_SOURCES << source
  source
end

private def user_with(avatar_url : String) : ContributorMural::ResolvedUser
  ContributorMural::ResolvedUser.new("tester", avatar_url: avatar_url)
end

# Streams `chunks` of 64 KiB with no Content-Length, and reports how much it
# managed to push before the client stopped reading.
private def with_endless_server(chunks : Int32, &)
  written = 0_i64
  server = HTTP::Server.new do |context|
    context.response.content_type = "image/png"
    chunk = Bytes.new(64 * 1024, 0_u8)
    PNG_MAGIC.to_slice.copy_to(chunk)
    chunks.times do
      context.response.write(chunk)
      written += chunk.size
    end
  rescue
    # The client hung up mid-body; that is the point of the test.
  end
  address = server.bind_unused_port "127.0.0.1"
  spawn { server.listen }
  begin
    yield "http://#{address}/huge.png", -> { written }
  ensure
    server.close
  end
end

# Answers with each status in `script` in turn, repeating the last one forever,
# so a retry policy can be exercised without another branch in the server above.
private def with_scripted_server(script : Array(Int32), retry_after : String? = nil, &)
  attempts = 0
  server = HTTP::Server.new do |context|
    attempts += 1
    status = script[Math.min(attempts - 1, script.size - 1)]
    if status == 200
      context.response.content_type = "image/png"
      context.response.print "#{PNG_MAGIC}SCRIPTED"
    else
      context.response.status_code = status
      context.response.headers["Retry-After"] = retry_after if retry_after
    end
  end
  address = server.bind_unused_port "127.0.0.1"
  spawn { server.listen }
  begin
    yield "http://#{address}/avatar.png", -> { attempts }
  ensure
    server.close
  end
end

describe ContributorMural::HTTPAvatarSource do
  describe "#url_for" do
    it "appends the size to explicit avatar URLs" do
      source = avatar_source
      source.url_for(user_with("https://example.com/a.png"), 128)
        .should eq("https://example.com/a.png?s=128")
      source.url_for(user_with("https://example.com/a.png?v=4"), 128)
        .should eq("https://example.com/a.png?v=4&s=128")
    end

    it "derives the GitHub avatar URL from the login" do
      source = avatar_source
      user = ContributorMural::ResolvedUser.new("hahwul")
      source.url_for(user, 128).should eq("https://github.com/hahwul.png?size=128")
    end
  end

  describe "local avatars" do
    it "detects the raster type of a workspace-relative file from its bytes" do
      workspace = File.tempname("mural_avatars")
      Dir.mkdir_p(File.join(workspace, "assets"))
      png = File.read(SpecHelper.fixture("silhouette", "ell.png"))
      File.write(File.join(workspace, "assets/logo.webp"), png)
      begin
        source = avatar_source(workspace)
        user = user_with("assets/logo.webp")
        source.url_for(user, 64).should eq("file:assets/logo.webp")
        bytes, content_type = source.fetch(user, 64)
        bytes.should eq(png.to_slice)
        content_type.should eq("image/png")
      ensure
        FileUtils.rm_rf(workspace)
      end
    end

    it "rejects non-image files with an image extension" do
      workspace = File.tempname("mural_avatars")
      Dir.mkdir(workspace)
      begin
        File.write(File.join(workspace, "logo.png"), "placeholder text")
        File.write(File.join(workspace, "logo.svg"), "placeholder text")
        source = avatar_source(workspace)
        {"logo.png", "logo.svg"}.each do |path|
          expect_raises(ContributorMural::AvatarError, "local avatar is not an image: #{path}") do
            source.fetch(user_with(path), 64)
          end
        end
      ensure
        FileUtils.rm_rf(workspace)
      end
    end

    it "keeps support for workspace-relative SVG avatars" do
      workspace = File.tempname("mural_avatars")
      Dir.mkdir(workspace)
      begin
        svg = File.read(SpecHelper.fixture("silhouette", "ell.svg"))
        File.write(File.join(workspace, "logo.svg"), svg)
        avatar_source(workspace).fetch(user_with("logo.svg"), 64).should eq({svg.to_slice, "image/svg+xml"})
      ensure
        FileUtils.rm_rf(workspace)
      end
    end

    it "fails like a 404 when the file is missing" do
      source = avatar_source(File.tempname("mural_nowhere"))
      error = expect_raises(ContributorMural::AvatarError, /not found/) do
        source.fetch(user_with("assets/gone.png"), 64)
      end
      error.status.should eq(404)
    end

    it "rejects unsupported extensions" do
      expect_raises(ContributorMural::AvatarError, /unsupported local avatar type/) do
        avatar_source.fetch(user_with("assets/logo.bmp"), 64)
      end
    end

    it "refuses symlinks pointing outside the workspace" do
      workspace = File.tempname("mural_symlink")
      outside = File.tempname("mural_outside")
      Dir.mkdir_p(File.join(workspace, "assets"))
      File.write(outside, "SECRET")
      File.symlink(outside, File.join(workspace, "assets/logo.png"))
      begin
        expect_raises(ContributorMural::AvatarError, /escapes the repository/) do
          avatar_source(workspace).fetch(user_with("assets/logo.png"), 64)
        end
      ensure
        FileUtils.rm_rf(workspace)
        File.delete?(outside)
      end
    end

    it "turns unreadable files into AvatarError instead of crashing the fiber" do
      workspace = File.tempname("mural_perm")
      Dir.mkdir_p(File.join(workspace, "assets"))
      path = File.join(workspace, "assets/logo.png")
      File.write(path, "x")
      File.chmod(path, 0o000)
      begin
        expect_raises(ContributorMural::AvatarError, /could not be read/) do
          avatar_source(workspace).fetch(user_with("assets/logo.png"), 64)
        end
      ensure
        File.chmod(path, 0o644) rescue nil
        FileUtils.rm_rf(workspace)
      end
    end
  end

  describe "#fetch" do
    it "returns bytes and content type" do
      with_test_server do |base, _requests|
        source = avatar_source(backoff_base: 0.seconds, allow_local_targets: true)
        bytes, content_type = source.fetch(user_with("#{base}/ok.png"), 64)
        String.new(bytes).should eq("#{JPEG_MAGIC}JPEGDATA")
        content_type.should eq("image/jpeg")
      end
    end

    it "follows absolute and relative redirects" do
      with_test_server do |base, _requests|
        source = avatar_source(backoff_base: 0.seconds, allow_local_redirects: true)
        bytes, _ = source.fetch(user_with("#{base}/redirect"), 64)
        String.new(bytes).should eq("#{JPEG_MAGIC}JPEGDATA")

        bytes, _ = source.fetch(user_with("#{base}/relative-redirect"), 64)
        String.new(bytes).should eq("#{JPEG_MAGIC}JPEGDATA")
      end
    end

    it "gives up on redirect loops without retrying them" do
      with_test_server do |base, requests|
        source = avatar_source(backoff_base: 0.seconds, allow_local_redirects: true)
        expect_raises(ContributorMural::AvatarError, /too many redirects/) do
          source.fetch(user_with("#{base}/loop"), 64)
        end
        # One request plus the five redirects allowed after it.
        requests.count("/loop").should eq(ContributorMural::HTTPAvatarSource::MAX_REDIRECTS + 1)
      end
    end

    it "does not retry a 404" do
      with_test_server do |base, requests|
        source = avatar_source(backoff_base: 0.seconds, allow_local_targets: true)
        error = expect_raises(ContributorMural::AvatarError, /404/) do
          source.fetch(user_with("#{base}/missing"), 64)
        end
        error.status.should eq(404)
        requests.count("/missing").should eq(1)
      end
    end

    it "reads the type off the bytes, whatever the header says" do
      with_test_server do |base, _requests|
        source = avatar_source(backoff_base: 0.seconds, allow_local_targets: true)
        # `@@@` would make MIME parsing raise.
        _, content_type = source.fetch(user_with("#{base}/bad-mime"), 64)
        content_type.should eq("image/png")
        _, content_type = source.fetch(user_with("#{base}/ok.png"), 64)
        content_type.should eq("image/jpeg")
      end
    end

    it "takes an SVG whose root tag sits past a long prolog" do
      server = HTTP::Server.new do |context|
        context.response.content_type = "image/svg+xml"
        context.response.print %(<?xml version="1.0"?>\n<!-- #{"licence " * 300} -->\n<svg xmlns="http://www.w3.org/2000/svg"/>)
      end
      address = server.bind_unused_port "127.0.0.1"
      spawn { server.listen }
      begin
        source = avatar_source(backoff_base: 0.seconds, allow_local_targets: true)
        _, content_type = source.fetch(user_with("http://#{address}/logo.svg"), 64)
        content_type.should eq("image/svg+xml")
      ensure
        server.close
      end
    end

    # A throttle page answered 200 was embedded as the person's face, so their
    # kept face was never salvaged and `fail_on_missing` never fired.
    it "refuses a body that is no image, after retrying it" do
      with_test_server do |base, requests|
        source = avatar_source(backoff_base: 0.seconds, allow_local_targets: true)
        expect_raises(ContributorMural::AvatarError, /not an image \(text\/html/) do
          source.fetch(user_with("#{base}/html"), 64)
        end
        requests.count("/html").should eq(ContributorMural::HTTPAvatarSource::MAX_ATTEMPTS)
      end
    end

    it "refuses redirects that leave https or target internal addresses" do
      with_test_server do |base, _requests|
        source = avatar_source(backoff_base: 0.seconds, allow_local_targets: true)
        expect_raises(ContributorMural::AvatarError, /non-https avatar redirect/) do
          source.fetch(user_with("#{base}/redirect"), 64)
        end
        expect_raises(ContributorMural::AvatarError, /internal address/) do
          source.fetch(user_with("#{base}/redirect-internal"), 64)
        end
      end
    end

    it "retries server errors and succeeds" do
      with_test_server do |base, requests|
        source = avatar_source(backoff_base: 0.seconds, allow_local_targets: true)
        bytes, _ = source.fetch(user_with("#{base}/flaky"), 64)
        String.new(bytes).should eq("#{PNG_MAGIC}RECOVERED")
        requests.count("/flaky").should eq(3)
      end
    end

    it "waits out throttling rather than dropping the face" do
      # A 429 is not a verdict on the avatar, but it used to be treated as one:
      # the status is under 500, so the fetch failed for good and that person
      # quietly went missing from the mural.
      with_scripted_server([429, 429, 200], retry_after: "0") do |url, attempts|
        source = avatar_source(backoff_base: 0.seconds, allow_local_targets: true)
        bytes, _ = source.fetch(user_with(url), 64)
        String.new(bytes).should eq("#{PNG_MAGIC}SCRIPTED")
        attempts.call.should eq(3)
      end
    end

    it "gives up on sustained throttling with the status intact" do
      with_scripted_server([429], retry_after: "0") do |url, attempts|
        source = avatar_source(backoff_base: 0.seconds, allow_local_targets: true)
        error = expect_raises(ContributorMural::AvatarError, /429/) do
          source.fetch(user_with(url), 64)
        end
        error.status.should eq(429)
        attempts.call.should eq(ContributorMural::HTTPAvatarSource::MAX_ATTEMPTS)
      end
    end

    it "does not retry a status that will not heal" do
      with_scripted_server([418]) do |url, attempts|
        source = avatar_source(backoff_base: 0.seconds, allow_local_targets: true)
        expect_raises(ContributorMural::AvatarError, /418/) do
          source.fetch(user_with(url), 64)
        end
        attempts.call.should eq(1)
      end
    end
  end

  # The size limit used to be checked against a body already in memory, which
  # means it only ever rejected the bodies small enough to have fit. This one
  # answers with 128 MiB and never sends a Content-Length, so nothing but the
  # reading itself can stop it.
  describe "how much it will accept" do
    it "stops reading an oversized body instead of buffering it" do
      with_endless_server(2048) do |url, written|
        source = avatar_source(backoff_base: 0.seconds, allow_local_targets: true)
        expect_raises(ContributorMural::AvatarError, /too large/) do
          source.fetch(user_with(url), 64)
        end
        limit = ContributorMural::HTTPAvatarSource::MAX_BYTES
        # Whatever the server had already pushed into the socket buffer counts,
        # so this is not exact — but it is a long way short of 128 MiB.
        written.call.should be < limit * 2
      end
    end

    it "accepts a body that fits" do
      with_endless_server(1) do |url, _written|
        source = avatar_source(backoff_base: 0.seconds, allow_local_targets: true)
        bytes, content_type = source.fetch(user_with(url), 64)
        bytes.size.should eq(64 * 1024)
        content_type.should eq("image/png")
      end
    end
  end

  # What comes back from an avatar fetch is base64-embedded into a file the run
  # commits, so the address it came from is a policy question. Redirects were
  # already held to it; the first request was not, and on a workflow that builds
  # a mural from a pull request that address is the contributor's to choose.
  describe "where it will fetch from" do
    it "refuses an internal address given as the avatar_url itself" do
      source = avatar_source(backoff_base: 0.seconds)
      {"127.0.0.1", "169.254.169.254", "10.0.0.1", "192.168.1.1", "[::1]", "0.0.0.0",
       "[::ffff:169.254.169.254]", "[::ffff:a00:1]", "[::a9fe:a9fe]", "[64:ff9b::a9fe:a9fe]",
       "100.100.100.200", "0.1.2.3"}.each do |host|
        error = expect_raises(ContributorMural::AvatarError, /runner's own network/) do
          source.fetch(user_with("http://#{host}/secret.png"), 64)
        end
        # 400 rather than a retryable status: this will read the same way in a
        # second, and the message is the whole answer.
        error.status.should eq(400)
      end
    end

    it "refuses localhost by name" do
      source = avatar_source(backoff_base: 0.seconds)
      expect_raises(ContributorMural::AvatarError, /runner's own network/) do
        source.fetch(user_with("https://localhost/secret.png"), 64)
      end
    end

    # Spelling is not the question — where the name points is. A literal-only
    # check let the decimal form of a loopback address straight through.
    it "refuses a name that resolves to an internal address" do
      decimal = begin
        Socket::Addrinfo.resolve("2130706433", 80, type: Socket::Type::STREAM)
          .any?(&.ip_address.loopback?)
      rescue Socket::Error
        false
      end

      if decimal
        source = avatar_source(backoff_base: 0.seconds)
        expect_raises(ContributorMural::AvatarError, /runner's own network/) do
          source.fetch(user_with("http://2130706433/secret.png"), 64)
        end
      else
        # Some resolvers (musl) do not accept the decimal form at all, which
        # closes this door by itself.
        decimal.should be_false
      end
    end

    it "still refuses a redirect that lands on an internal address" do
      with_test_server do |base, _requests|
        source = avatar_source(backoff_base: 0.seconds, allow_local_targets: true)
        {"/redirect-internal", "/redirect-internal-v6"}.each do |path|
          expect_raises(ContributorMural::AvatarError, /internal address/) do
            source.fetch(user_with("#{base}#{path}"), 64)
          end
        end
      end
    end

    it "leaves a public host alone" do
      # Resolves, is not internal, and the fetch fails on the request rather
      # than on the policy — which is what a real avatar host has to do.
      source = avatar_source(backoff_base: 0.seconds)
      error = expect_raises(ContributorMural::AvatarError) do
        source.fetch(user_with("https://example.invalid/avatar.png"), 64)
      end
      error.message.to_s.should_not match(/runner's own network/)
    end
  end
end

private def response_with(retry_after : String?) : HTTP::Client::Response
  headers = HTTP::Headers.new
  headers["Retry-After"] = retry_after if retry_after
  HTTP::Client::Response.new(429, body: "", headers: headers)
end

describe "ContributorMural.retry_after" do
  it "reads the delta-seconds form" do
    ContributorMural.retry_after(response_with("5"), 30.seconds).should eq(5.seconds)
  end

  it "never waits longer than the cap, however long the server asks" do
    # A server may name any delay it likes; we still have a job to finish.
    ContributorMural.retry_after(response_with("86400"), 30.seconds).should eq(30.seconds)
  end

  it "treats zero as a real answer" do
    ContributorMural.retry_after(response_with("0"), 30.seconds).should eq(0.seconds)
  end

  it "ignores an absent, negative or non-numeric value" do
    # The HTTP-date form lands here: legal, but a clock-skewed runner would read
    # it as a wait of hours, so the caller's own bounded backoff is safer.
    ContributorMural.retry_after(response_with(nil), 30.seconds).should be_nil
    ContributorMural.retry_after(response_with("-5"), 30.seconds).should be_nil
    ContributorMural.retry_after(response_with("Wed, 21 Oct 2015 07:28:00 GMT"), 30.seconds).should be_nil
  end
end
