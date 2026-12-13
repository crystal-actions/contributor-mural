require "yaml"

module ContributorMural
  class ConfigError < Exception
    getter line : Int32?

    def initialize(message : String, @line : Int32? = nil)
      super(message)
    end
  end

  # Whether a name may stand as one segment of an API path.
  #
  # GitHub logins are letters, digits and hyphens; repository names add dots
  # and underscores. Anything outside that set either has no business in a name
  # or changes what the path means once it is pasted into one: `?` turns the
  # rest of the route into a query string, `#` truncates it, and `..` walks up
  # out of it — all of which reach a real endpoint and come back as a puzzling
  # error about GitHub rather than about the config that caused it.
  def self.path_segment?(value : String) : Bool
    value.matches?(/\A[A-Za-z0-9._-]+\z/) && value != "." && value != ".."
  end

  # Whether a path a config names reaches outside the repository it is
  # relative to, before the filesystem is asked: absolute, or climbing out.
  def self.outside_repository?(path : String) : Bool
    path.starts_with?('/') || Path[path].parts.includes?("..")
  end

  # Parses a nilable field as the type it holds. Left to itself, `T?` parses
  # as a union, and a union that fails says only "Couldn't parse (T | Nil)" —
  # the typo inside a `contributors:` block or an `outputs` entry, which is
  # the actual mistake, is thrown away. Null never reaches here: the
  # serializer settles it before asking a converter.
  module Direct(T)
    def self.from_yaml(ctx : YAML::ParseContext, node : YAML::Nodes::Node) : T
      T.new(ctx, node)
    end
  end

  enum Style
    Grid
    Honeycomb
    Mosaic
    Spiral
    Orbit
    Voronoi
    Stencil
    Silhouette
    Constellation
    Skyline
    Metro
    Pebble
  end

  enum Shape
    Circle
    Rounded
    Square
  end

  enum SortMode
    Weight
    Login
    None
  end

  class Config
    include YAML::Serializable
    include YAML::Serializable::Strict

    DEFAULT_OUTPUT = "CONTRIBUTOR_MURAL.svg"

    property style : Style = Style::Grid
    # Nil when left out, so writing the default next to `outputs` is caught
    # like any other value would be — not silently ignored.
    @[YAML::Field(converter: ContributorMural::Direct(String))]
    property output : String? = nil
    @[YAML::Field(converter: ContributorMural::Direct(Array(OutputEntry)))]
    property outputs : Array(OutputEntry)? = nil
    property users : Array(UserEntry) = [] of UserEntry
    @[YAML::Field(converter: ContributorMural::Direct(Array(String)))]
    property groups : Array(String)? = nil
    # Every source block is enabled by being written down; nil means the key
    # was left out of the config entirely.
    @[YAML::Field(converter: ContributorMural::Direct(ContributorsConfig))]
    property contributors : ContributorsConfig? = nil
    @[YAML::Field(converter: ContributorMural::Direct(MembersConfig))]
    property members : MembersConfig? = nil
    @[YAML::Field(converter: ContributorMural::Direct(StargazersConfig))]
    property stargazers : StargazersConfig? = nil
    @[YAML::Field(converter: ContributorMural::Direct(SponsorsConfig))]
    property sponsors : SponsorsConfig? = nil
    property exclude : Array(String) = [] of String
    property sort : SortMode = SortMode::Weight
    @[YAML::Field(converter: ContributorMural::Direct(Int32))]
    property limit : Int32? = nil
    property? fail_on_missing : Bool = false
    property grid : GridConfig = GridConfig.new
    property honeycomb : HoneycombConfig = HoneycombConfig.new
    property mosaic : MosaicConfig = MosaicConfig.new
    property spiral : SpiralConfig = SpiralConfig.new
    property orbit : OrbitConfig = OrbitConfig.new
    property voronoi : VoronoiConfig = VoronoiConfig.new
    property stencil : StencilConfig = StencilConfig.new
    property silhouette : SilhouetteConfig = SilhouetteConfig.new
    property constellation : ConstellationConfig = ConstellationConfig.new
    property skyline : SkylineConfig = SkylineConfig.new
    property metro : MetroConfig = MetroConfig.new
    property pebble : PebbleConfig = PebbleConfig.new
    property theme : ThemeConfig = ThemeConfig.new
    property interaction : InteractionConfig = InteractionConfig.new
    property png : PngConfig = PngConfig.new

    def self.empty : Config
      parse("{}")
    end

    # True when any configured source needs the GitHub API.
    def api_sources? : Bool
      !contributors.nil? || !members.nil? || !stargazers.nil? || !sponsors.nil?
    end

    def self.load(path : String) : Config
      raise ConfigError.new("config file not found: #{path}") unless File.exists?(path)
      # `exists?` is not `readable?`: the path can be a directory, or a file the
      # container user cannot open. Both are ordinary mistakes — a `config`
      # input pointing at the wrong thing — and both reached the top of the
      # program as an unhandled exception, which in a workflow log means a
      # Crystal stack trace and no annotation at all.
      config =
        begin
          parse(File.read(path))
        rescue ex : IO::Error
          raise ConfigError.new("config file could not be read: #{path} (#{ex.message})")
        end
      config.validate!
      config
    end

    # Source blocks whose fields are all optional, so writing the key with
    # nothing under it is a complete configuration.
    private DEFAULTABLE_BLOCKS = %w[contributors stargazers sponsors]

    def self.parse(yaml : String) : Config
      reject_discarded_content(yaml)
      begin
        config = from_yaml(yaml)
      rescue ex : YAML::ParseException
        raise ConfigError.new("invalid config: #{friendly_parse_error(ex.message)}", ex.line_number)
      end
      config.enable_bare_blocks(yaml)
      config
    end

    # Config the parser reads past without complaining about, and which
    # therefore never reaches the mural.
    #
    # Both of these are legal YAML and both are silent — the run succeeds, and
    # whatever was written below the discarded point simply is not in the
    # picture. That is the worst way for a config mistake to behave, because
    # the only symptom is a wall missing people, which reads as a bug in the
    # sources rather than as something to go and fix in the file.
    private def self.reject_discarded_content(yaml : String) : Nil
      documents =
        begin
          YAML::Nodes.parse_all(yaml)
        rescue YAML::ParseException
          # Malformed input; `from_yaml` reports it with a line number.
          return
        end

      # A closing `---` with nothing after it is an empty document, not ignored
      # content.
      if second = documents[1..]?.try &.find { |doc| !empty_document?(doc) }
        raise ConfigError.new(
          "`---` starts a second YAML document and everything after it is ignored — " \
          "this file must be one document",
          second.start_line)
      end

      documents.first?.try(&.nodes.first?).try { |root| reject_duplicate_keys(root) }
    end

    private def self.empty_document?(document : YAML::Nodes::Document) : Bool
      root = document.nodes.first?
      root.nil? || (root.is_a?(YAML::Nodes::Scalar) && YAML::Schema::Core.parse_null?(root))
    end

    # At every depth: `columns` set twice under `grid:`, or `weight` twice in one
    # user entry, is the same silent last-wins as a repeated top-level key.
    private def self.reject_duplicate_keys(node : YAML::Nodes::Node) : Nil
      case node
      when YAML::Nodes::Mapping
        seen = Set(String).new
        node.each do |key, value|
          name = key.as?(YAML::Nodes::Scalar).try(&.value)
          unless name.nil? || seen.add?(name)
            raise ConfigError.new(
              "`#{name}` is set twice — YAML keeps only the last one, so everything " \
              "written under the first is ignored",
              key.start_line)
          end
          reject_duplicate_keys(value)
        end
      when YAML::Nodes::Sequence
        node.each { |child| reject_duplicate_keys(child) }
      end
    end

    # `contributors:` with nothing under it reads as YAML null, which would
    # otherwise look like "not configured". Writing the key is the whole
    # opt-in, so promote those to a default block.
    protected def enable_bare_blocks(yaml : String) : Nil
      document =
        begin
          YAML.parse(yaml)
        rescue YAML::ParseException
          return
        end
      mapping = document.as_h?
      return unless mapping

      mapping.each do |key, value|
        next unless value.raw.nil?
        case key.as_s?
        when "contributors" then self.contributors = ContributorsConfig.new
        when "stargazers"   then self.stargazers = StargazersConfig.new
        when "sponsors"     then self.sponsors = SponsorsConfig.new
        when "members"
          raise ConfigError.new("`members` needs an `org` — for example:\nmembers:\n  org: your-org")
        end
      end
    end

    # Crystal reports enum failures with its own type names
    # ("Unknown enum ContributorMural::Style value: \"gird\""). Rewrite those into
    # the field's vocabulary, listing what is actually accepted.
    private def self.friendly_parse_error(message : String?) : String
      return "could not be parsed" unless message

      # `source:` was replaced by writing the source blocks themselves.
      # Top-level only: `sources:`, or a `source` key inside a user entry, is an
      # ordinary unknown key and gets the ordinary message.
      if message.matches?(/Unknown yaml attribute: source at line \d+, column 1\b/)
        return "`source` was removed — list the sources you want instead, " \
               "e.g. a `users:` list and/or a `contributors:` block"
      end

      match = message.match(/Unknown enum ContributorMural::(\w+) value: (".*?")/)
      return message unless match

      values =
        case match[1]
        when "Style"       then Style.names
        when "Shape"       then Shape.names
        when "SortMode"    then SortMode.names
        when "ThemeMode"   then ThemeMode.names
        when "HoverEffect" then HoverEffect.names
        when "Ink"         then Ink.names
        else                    [] of String
        end
      return message if values.empty?
      # Name the version: this list is authoritative only for the build that
      # printed it, and a stale image rejecting a style that does exist is
      # exactly the error that reads as "your config is wrong".
      field = match[1] == "HoverEffect" ? "`interaction.hover`: " : ""
      "#{field}unknown value #{match[2]} (expected one of: #{values.map(&.downcase).join(", ")}) " \
      "— reported by contributor-mural v#{VERSION}"
    end

    # The (path, style, mode override) tuples to render: the `outputs` array
    # when present, otherwise the single `output`/`style` pair.
    def render_targets : Array({String, Style, ThemeMode?})
      if entries = outputs
        entries.map { |entry| {entry.path, entry.style || style, entry.mode} }
      else
        [{output || DEFAULT_OUTPUT, style, nil.as(ThemeMode?)}]
      end
    end

    def validate! : Nil
      errors = [] of String

      if users.empty? && !api_sources?
        errors << "nothing to render: add a `users` list, a `contributors:` block, " \
                  "or one of `members`/`stargazers`/`sponsors`"
      end

      validate_users(errors)
      validate_outputs(errors)
      validate_groups(errors)

      if lim = limit
        errors << "`limit` must be >= 1" if lim < 1
      end
      validate_api_sources(errors)

      errors.concat(grid.validate)
      errors.concat(honeycomb.validate)
      errors.concat(mosaic.validate)
      errors.concat(spiral.validate)
      errors.concat(orbit.validate)
      errors.concat(voronoi.validate)
      errors.concat(stencil.validate)
      errors.concat(silhouette.validate(render_targets.any? { |_path, style, _mode| style.silhouette? }))
      errors.concat(constellation.validate)
      errors.concat(skyline.validate)
      errors.concat(metro.validate)
      errors.concat(pebble.validate)
      errors.concat(theme.validate)

      raise ConfigError.new(errors.join("; ")) unless errors.empty?
    end

    private def validate_users(errors : Array(String)) : Nil
      seen = Set(String).new
      users.each do |user|
        errors << "user entry with empty `login`" if user.login.strip.empty?
        # Blank is not "unset": an empty role or group draws an empty line or
        # section title and grows the picture to hold it.
        {"name" => user.name, "role" => user.role, "group" => user.group}.each do |key, value|
          errors << "user #{user.login}: `#{key}` must not be empty" if value.try(&.strip.empty?)
        end
        errors << "duplicate user login: #{user.login}" unless seen.add?(user.login.downcase)
        # 0 is the rung below everything a source can report: GitHub counts a
        # contributor from one commit up and a sponsor from one dollar up, so
        # the only people who can stand there are the ones no source measured.
        # Without it, someone credited for a bug report weighs exactly as much
        # as whoever has a single commit, and the two of them are separated by
        # nothing but the alphabet.
        if weight = user.weight
          errors << "user #{user.login}: `weight` must be >= 0" if weight < 0
        end
        # Emphasis, not free rein: past 2x one avatar starts deciding the
        # layout for everyone else, and every style here has to keep the
        # people around it in the same picture.
        if scale = user.scale
          errors << "user #{user.login}: `scale` must be between 1 and 2" unless (1.0..2.0).includes?(scale)
        end
        validate_also_in(errors, user)
        validate_user_urls(errors, user)
      end
    end

    # The two ways an additive placement goes wrong on its own — an empty
    # entry, or the same section named twice — say nothing about `groups:`, so
    # they are caught here rather than by the typo guard, which only runs when
    # `groups:` is written down at all.
    private def validate_also_in(errors : Array(String), user : UserEntry) : Nil
      return unless extra = user.also_in
      named = extra.reject(&.strip.empty?)
      errors << "user #{user.login}: `also_in` entries must not be empty" if named.size != extra.size
      errors << "user #{user.login}: duplicate `also_in` entries" if named.uniq.size != named.size
      if (group = user.group) && named.includes?(group)
        errors << "user #{user.login}: `also_in` repeats `group` #{group.inspect}"
      end
    end

    private def validate_user_urls(errors : Array(String), user : UserEntry) : Nil
      if (avatar = user.avatar_url) && !avatar.matches?(%r{\Ahttps?://}i)
        if avatar.strip.empty?
          errors << "user #{user.login}: `avatar_url` must not be empty"
        elsif avatar.matches?(%r{\A([a-z][a-z0-9+.-]*://|data:)}i)
          errors << "user #{user.login}: `avatar_url` must be http(s) or a file in the repository: #{avatar}"
        elsif ContributorMural.outside_repository?(avatar)
          errors << "user #{user.login}: local `avatar_url` must be relative to the repository: #{avatar}"
        end
      end
      # The link lands in an <a href> inside a committed file; keep it to
      # schemes that cannot execute.
      if (link = user.link) && !link.matches?(%r{\A(https?://|mailto:|/|\#)}i)
        errors << "user #{user.login}: `link` must be http(s), mailto, or a repository-relative path: #{link}"
      end
    end

    private def validate_api_sources(errors : Array(String)) : Nil
      if block = contributors
        validate_max(errors, "contributors", block.max)
        validate_repo(errors, "contributors", block.repo)
        if repos = block.repos
          errors << "contributors: use either `repo` or `repos`, not both" if block.repo
          errors << "contributors `repos` must not be empty" if repos.empty?
          errors << "contributors `repos` must not contain duplicates (case-insensitive)" if repos.map(&.downcase).uniq!.size != repos.size
          repos.each_with_index { |repo, index| validate_repo(errors, "contributors", repo, "repos[#{index}]") }
        end
        block.validate_defaults(errors, "contributors")
      end
      if block = members
        if block.org.strip.empty?
          errors << "members `org` must not be empty"
        elsif !ContributorMural.path_segment?(block.org)
          errors << "members `org` must be a plain organization name: #{block.org.inspect}"
        end
        validate_max(errors, "members", block.max)
        block.validate_defaults(errors, "members")
      end
      if block = stargazers
        validate_max(errors, "stargazers", block.max)
        validate_repo(errors, "stargazers", block.repo)
        block.validate_defaults(errors, "stargazers")
      end
      if block = sponsors
        validate_max(errors, "sponsors", block.max)
        block.validate_defaults(errors, "sponsors")
      end
    end

    # Capped well below Int32: `max: 2147483647`, written to mean "no limit",
    # overflowed the page arithmetic into a stack trace.
    private def validate_max(errors : Array(String), section : String, max : Int32) : Nil
      errors << "#{section} `max` must be between 1 and #{MAX_SOURCE_USERS}" unless (1..MAX_SOURCE_USERS).includes?(max)
    end

    MAX_SOURCE_USERS = 100_000

    # `repo` is optional — left out, it comes from GITHUB_REPOSITORY at run
    # time and the API client checks it there. Written down, it can be checked
    # here, where the error names the file and the line.
    private def validate_repo(errors : Array(String), section : String, repo : String?, key : String = "repo") : Nil
      return unless repo
      owner, slash, name = repo.partition('/')
      return if !slash.empty? && ContributorMural.path_segment?(owner) &&
                ContributorMural.path_segment?(name)
      errors << "#{section} `#{key}` must look like owner/name: #{repo.inspect}"
    end

    private def validate_groups(errors : Array(String)) : Nil
      if explicit = groups
        errors << "`groups` entries must not be empty" if explicit.any?(&.strip.empty?)
        errors << "duplicate `groups` entries" if explicit.uniq.size != explicit.size

        known = explicit.to_set
        users.each do |user|
          if group = user.group
            errors << "user #{user.login}: group #{group.inspect} is not listed in `groups`" unless known.includes?(group)
          end
          # A section named in `also_in` is as much a placement as `group` is,
          # and so is as easy to mistype. The key is named in the message
          # because the two lists sit next to each other on the same entry.
          user.also_in.try &.each do |extra|
            next if known.includes?(extra) || extra.strip.empty?
            errors << "user #{user.login}: `also_in` group #{extra.inspect} is not listed in `groups`"
          end
        end
        {
          "contributors" => contributors.try(&.group),
          "members"      => members.try(&.group),
          "stargazers"   => stargazers.try(&.group),
          "sponsors"     => sponsors.try(&.group),
        }.each do |section, group|
          next unless group
          errors << "#{section}: group #{group.inspect} is not listed in `groups`" unless known.includes?(group)
        end
      end
    end

    private def validate_outputs(errors : Array(String)) : Nil
      if (entries = outputs) && entries.empty?
        errors << "`outputs` must not be empty — remove it to use `output` instead"
      end
      if outputs && output
        errors << "`output` is ignored when `outputs` is set — keep only one of them"
      end

      paths = render_targets.map(&.first)
      paths.each { |path| validate_output_path(path, errors) }
      # Compared as the files they name rather than as the strings they were
      # written as: `./wall.svg` and `wall.svg` are one output, and the run
      # would otherwise render both, overwrite the first with the second, and
      # report two paths for the one file it left behind.
      written = paths.map { |path| Path[path].normalize.to_s }
      errors << "duplicate output paths" if written.uniq!.size != paths.size
      errors << "png `scale` must be positive" if png.scale <= 0
      errors << "png `scale` must be <= 8" if png.scale > 8
    end

    private def validate_output_path(path : String, errors : Array(String)) : Nil
      if path.strip.empty?
        errors << "output path must not be empty"
      elsif !path.ends_with?(".svg") && !path.ends_with?(".png")
        errors << "output path must end with .svg or .png: #{path}"
      end
      if ContributorMural.outside_repository?(path)
        errors << "output path must be relative to the repository: #{path}"
      end
      if path.matches?(/[\x00-\x1f]/)
        errors << "output path must not contain control characters: #{path.inspect}"
      end
      # `paths` is a comma-separated output; a comma inside one entry splits it
      # into names that do not exist.
      errors << "output path must not contain a comma: #{path}" if path.includes?(',')
    end
  end

  class OutputEntry
    include YAML::Serializable
    include YAML::Serializable::Strict

    property path : String
    @[YAML::Field(converter: ContributorMural::Direct(Style))]
    property style : Style? = nil
    # Per-output theme mode override, e.g. a light/dark PNG or SVG pair.
    @[YAML::Field(converter: ContributorMural::Direct(ThemeMode))]
    property mode : ThemeMode? = nil
  end

  # Accepts `scale: 2` as well as `scale: 1.5`; YAML's Float64 converter
  # rejects bare integers, which reads as a bug to anyone writing a round
  # number.
  module NumberConverter
    def self.from_yaml(ctx : YAML::ParseContext, node : YAML::Nodes::Node) : Float64
      unless node.is_a?(YAML::Nodes::Scalar)
        node.raise "Expected a number"
      end
      # `nan` and `inf` parse as floats, and NaN then slips past every `<` and
      # `>` a validator tests it with.
      value = node.value.to_f64?
      return value if value && value.finite?
      node.raise("Expected a number, not #{node.value.inspect}")
    end

    def self.to_yaml(value : Float64, yaml : YAML::Nodes::Builder) : Nil
      value.to_yaml(yaml)
    end
  end

  enum HoverEffect
    None
    Spotlight
  end

  class InteractionConfig
    include YAML::Serializable
    include YAML::Serializable::Strict

    property hover : HoverEffect = HoverEffect::None

    def initialize
    end
  end

  class PngConfig
    include YAML::Serializable
    include YAML::Serializable::Strict

    @[YAML::Field(converter: ContributorMural::NumberConverter)]
    property scale : Float64 = 2.0

    def initialize
    end
  end

  class UserEntry
    include YAML::Serializable
    include YAML::Serializable::Strict

    property login : String
    @[YAML::Field(converter: ContributorMural::Direct(String))]
    property name : String? = nil
    @[YAML::Field(converter: ContributorMural::Direct(String))]
    property link : String? = nil
    @[YAML::Field(converter: ContributorMural::Direct(String))]
    property avatar_url : String? = nil
    @[YAML::Field(converter: ContributorMural::Direct(Int32))]
    property weight : Int32? = nil
    # Size multiplier for one person, applied after the ranking every style
    # does for itself. `weight` says where someone stands in the list, which
    # is not the same question as how large to draw them: a rank is relative
    # to everyone else and moves whenever the list does. Honoured by the
    # styles that derive a size per user (mosaic, spiral, orbit,
    # constellation, pebble, and skyline — the latter in height).
    @[YAML::Field(converter: ContributorMural::NumberConverter)]
    property scale : Float64? = nil
    @[YAML::Field(converter: ContributorMural::Direct(String))]
    property role : String? = nil
    @[YAML::Field(converter: ContributorMural::Direct(String))]
    property group : String? = nil
    # Extra sections this person appears in, on top of `group`. `group` stays
    # the primary placement — where someone lives, and the one an API source
    # can be overruled on — and this is the additive list of walls they also
    # belong on. Written as a separate key rather than by letting `group` take
    # a sequence: the top-level `groups:` already means section *order*, and a
    # plural key at user level would read as that same thing one scope down.
    @[YAML::Field(converter: ContributorMural::Direct(Array(String)))]
    property also_in : Array(String)? = nil
  end

  # What a source asserts about everyone it yields.
  #
  # A source decides who is on the wall; these decide how they appear once they
  # are on it — which section they are filed under, what the role line under
  # their name reads, and where they stand in the ranking. All three are
  # defaults rather than decisions: a `users:` entry still wins field by field,
  # so the curated list carries the exceptions and nothing else.
  #
  # Shared rather than written onto each block, because they mean the same
  # thing on all four — and because it gives the API client one thing to be
  # handed instead of a lengthening row of loose arguments.
  module SourceDefaults
    @[YAML::Field(converter: ContributorMural::Direct(String))]
    property group : String? = nil
    # The role line for everyone from this source: `Code` on contributors,
    # `Sponsor` on sponsors. Without it a wall that uses roles to say what each
    # person did has to name every code contributor in `users:` purely to write
    # a role next to them — and the day someone lands their first commit they
    # appear beside those entries with a blank line until a human notices.
    #
    # Nothing is assumed for you: a source that does not name a role leaves the
    # line off, as it always has. A role appearing under every face changes the
    # size of the picture, which is not something to do to an existing wall on
    # an upgrade.
    @[YAML::Field(converter: ContributorMural::Direct(String))]
    property role : String? = nil
    # Flattens every user this source yields onto one rung, replacing whatever
    # the source itself counted — contribution counts, sponsor tier amounts.
    @[YAML::Field(converter: ContributorMural::Direct(Int32))]
    property weight : Int32? = nil

    # Named by section, because the four blocks are otherwise indistinguishable
    # in an error message.
    def validate_defaults(errors : Array(String), section : String) : Nil
      if value = weight
        errors << "#{section} `weight` must be >= 0" if value < 0
      end
      # A blank role is not "no role": it draws an empty line under every face
      # and grows the cell to hold it, which reads as a rendering bug rather
      # than as a stray pair of quotes in the config.
      if value = role
        errors << "#{section} `role` must not be empty" if value.strip.empty?
      end
      if value = group
        errors << "#{section} `group` must not be empty" if value.strip.empty?
      end
    end
  end

  class ContributorsConfig
    include YAML::Serializable
    include YAML::Serializable::Strict
    include SourceDefaults

    @[YAML::Field(converter: ContributorMural::Direct(String))]
    property repo : String? = nil
    @[YAML::Field(converter: ContributorMural::Direct(Array(String)))]
    property repos : Array(String)? = nil
    property? include_bots : Bool = false
    property? include_anonymous : Bool = false
    property max : Int32 = 100

    def initialize
    end
  end

  # Presence of the block enables the source.
  class MembersConfig
    include YAML::Serializable
    include YAML::Serializable::Strict
    include SourceDefaults

    property org : String
    property max : Int32 = 100
  end

  class StargazersConfig
    include YAML::Serializable
    include YAML::Serializable::Strict
    include SourceDefaults

    @[YAML::Field(converter: ContributorMural::Direct(String))]
    property repo : String? = nil
    property max : Int32 = 100

    def initialize
    end
  end

  class SponsorsConfig
    include YAML::Serializable
    include YAML::Serializable::Strict
    include SourceDefaults

    @[YAML::Field(converter: ContributorMural::Direct(String))]
    property login : String? = nil
    property max : Int32 = 100

    def initialize
    end
  end

  # A grid width: a fixed number of columns, or `auto` to let the headcount
  # decide.
  #
  # Its own type rather than a nilable Int32, because nil already means "the key
  # was left out" everywhere else in this file, and `auto` is the opposite of
  # that — a decision written down, asking the wall to re-decide its width every
  # time the list grows.
  struct ColumnCount
    AUTO = "auto"

    # nil is `auto`: no width was named, so the renderer picks one per wall.
    getter fixed : Int32?

    def initialize(@fixed : Int32?)
    end

    def self.auto : self
      new(nil)
    end

    def auto? : Bool
      fixed.nil?
    end

    def self.new(ctx : YAML::ParseContext, node : YAML::Nodes::Node) : self
      unless node.is_a?(YAML::Nodes::Scalar)
        node.raise "Expected a number or #{AUTO.inspect}"
      end
      return auto if node.value == AUTO
      new(node.value.to_i32? ||
          node.raise("Expected a number or #{AUTO.inspect}, not #{node.value.inspect}"))
    end

    def to_yaml(yaml : YAML::Nodes::Builder) : Nil
      (fixed || AUTO).to_yaml(yaml)
    end
  end

  class GridConfig
    include YAML::Serializable
    include YAML::Serializable::Strict

    property columns : ColumnCount = ColumnCount.new(8)
    # The widest row `columns: auto` will draw, and read only then — a number
    # under `columns` has already said how wide the wall gets.
    property max_columns : Int32 = 10
    property avatar_size : Int32 = 64
    property shape : Shape = Shape::Circle
    property margin : Int32 = 8
    property? show_names : Bool = true
    property truncate : Int32 = 12

    def initialize
    end

    # How many columns `count` people are drawn in.
    #
    # A written-down `columns` has always been a ceiling rather than a promise:
    # three people have never been drawn four columns wide. `auto` keeps that
    # and picks the ceiling too — the wall stays one row until `max_columns`,
    # then splits into the fewest rows that hold everyone and shares them out
    # evenly, so eleven people are 6 and 5 rather than 10 and a lone face
    # underneath.
    def columns_for(count : Int32) : Int32
      return 1 if count <= 1
      if fixed = columns.fixed
        return Math.min(fixed, count)
      end
      cap = Math.min(max_columns, count)
      rows = (count + cap - 1) // cap
      (count + rows - 1) // rows
    end

    def validate : Array(String)
      errors = [] of String
      if fixed = columns.fixed
        errors << "grid `columns` must be between 1 and 100, or `auto`" unless (1..100).includes?(fixed)
      end
      errors << "grid `max_columns` must be between 1 and 100" unless (1..100).includes?(max_columns)
      errors << "grid `avatar_size` must be between 8 and 512" unless (8..512).includes?(avatar_size)
      errors << "grid `margin` must be between 0 and 200" unless (0..200).includes?(margin)
      errors << "grid `truncate` must be >= 0" if truncate < 0
      errors
    end
  end

  class HoneycombConfig
    include YAML::Serializable
    include YAML::Serializable::Strict

    property columns : Int32 = 9
    property cell_size : Int32 = 72
    property gap : Int32 = 4

    def initialize
    end

    def validate : Array(String)
      errors = [] of String
      errors << "honeycomb `columns` must be between 1 and 100" unless (1..100).includes?(columns)
      errors << "honeycomb `cell_size` must be between 8 and 512" unless (8..512).includes?(cell_size)
      errors << "honeycomb `gap` must be between 0 and 200" unless (0..200).includes?(gap)
      errors
    end
  end

  class MosaicConfig
    include YAML::Serializable
    include YAML::Serializable::Strict

    property width : Int32 = 800
    property base_cell : Int32 = 48
    property tiers : Array(Int32) = [3, 2, 1]
    property gap : Int32 = 2

    def initialize
    end

    def validate : Array(String)
      errors = [] of String
      errors << "mosaic `base_cell` must be between 8 and 512" unless (8..512).includes?(base_cell)
      errors << "mosaic `width` must be >= `base_cell`" if width < base_cell
      errors << "mosaic `width` must be <= 8000" if width > 8000
      errors << "mosaic `gap` must be between 0 and 200" unless (0..200).includes?(gap)
      if tiers.empty?
        errors << "mosaic `tiers` must not be empty"
      elsif tiers.any? { |tier| tier < 1 || tier > 12 }
        errors << "mosaic `tiers` values must be between 1 and 12"
      end
      errors
    end
  end

  enum ThemeMode
    Auto
    Light
    Dark
  end

  record Palette,
    background : String,
    label_color : String,
    role_color : String,
    title_color : String

  class PaletteOverride
    include YAML::Serializable
    include YAML::Serializable::Strict

    @[YAML::Field(converter: ContributorMural::Direct(String))]
    property background : String? = nil
    @[YAML::Field(converter: ContributorMural::Direct(String))]
    property label_color : String? = nil
    @[YAML::Field(converter: ContributorMural::Direct(String))]
    property role_color : String? = nil
    @[YAML::Field(converter: ContributorMural::Direct(String))]
    property title_color : String? = nil

    def initialize
    end
  end

  class SpiralConfig
    include YAML::Serializable
    include YAML::Serializable::Strict

    property max_size : Int32 = 72
    property min_size : Int32 = 32
    property gap : Int32 = 6
    property shape : Shape = Shape::Circle

    def initialize
    end

    def validate : Array(String)
      errors = [] of String
      errors << "spiral `max_size` must be between 8 and 512" unless (8..512).includes?(max_size)
      errors << "spiral `min_size` must be between 8 and 512" unless (8..512).includes?(min_size)
      errors << "spiral `min_size` must not exceed `max_size`" if min_size > max_size
      errors << "spiral `gap` must be between 0 and 200" unless (0..200).includes?(gap)
      errors
    end
  end

  class OrbitConfig
    include YAML::Serializable
    include YAML::Serializable::Strict

    property center_size : Int32 = 104
    property avatar_size : Int32 = 56
    property min_size : Int32 = 36
    property ring_gap : Int32 = 22
    property gap : Int32 = 8
    property? rings : Bool = true

    def initialize
    end

    def validate : Array(String)
      errors = [] of String
      errors << "orbit `center_size` must be between 8 and 512" unless (8..512).includes?(center_size)
      errors << "orbit `avatar_size` must be between 8 and 512" unless (8..512).includes?(avatar_size)
      errors << "orbit `min_size` must be between 8 and 512" unless (8..512).includes?(min_size)
      errors << "orbit `min_size` must not exceed `avatar_size`" if min_size > avatar_size
      errors << "orbit `ring_gap` must be between 1 and 400" unless (1..400).includes?(ring_gap)
      errors << "orbit `gap` must be between 0 and 200" unless (0..200).includes?(gap)
      errors
    end
  end

  class VoronoiConfig
    include YAML::Serializable
    include YAML::Serializable::Strict

    property width : Int32 = 720
    property cell_size : Int32 = 96
    # How many rows to divide the wall into. Unset lets `cell_size` decide,
    # which keeps the cells near that pitch and adds rows as people arrive;
    # setting it fixes the rows instead and lets the cells take up the slack.
    @[YAML::Field(converter: ContributorMural::Direct(Int32))]
    property rows : Int32? = nil
    property gap : Int32 = 4
    @[YAML::Field(converter: ContributorMural::NumberConverter)]
    property jitter : Float64 = 0.5
    @[YAML::Field(converter: ContributorMural::NumberConverter)]
    property weight_influence : Float64 = 0.6
    property? outline : Bool = false

    def initialize
    end

    def validate : Array(String)
      errors = [] of String
      errors << "voronoi `width` must be between 64 and 8000" unless (64..8000).includes?(width)
      errors << "voronoi `cell_size` must be between 16 and 512" unless (16..512).includes?(cell_size)
      errors << "voronoi `cell_size` must not exceed `width`" if cell_size > width
      if count = rows
        errors << "voronoi `rows` must be between 1 and 64" unless (1..64).includes?(count)
      end
      errors << "voronoi `jitter` must be between 0 and 0.8" unless (0.0..0.8).includes?(jitter)
      errors << "voronoi `weight_influence` must be between 0 and 1" unless (0.0..1.0).includes?(weight_influence)
      errors << "voronoi `gap` must be between 0 and 64" unless (0..64).includes?(gap)
      # Every cell provably holds a disc of radius 0.25 * d_min around its
      # seed, and d_min is at least (1 - jitter) * pitch. The lead eats half
      # the gap off each side, so past this it could swallow a cell whole.
      if errors.empty? && gap > (limit = lead_limit)
        errors << "voronoi `gap` must be at most #{limit} for this `cell_size` and `jitter`"
      end
      errors
    end

    private def lead_limit : Int32
      (0.25 * (1.0 - jitter) * cell_size).floor.to_i
    end
  end

  class StencilConfig
    include YAML::Serializable
    include YAML::Serializable::Strict

    MAX_LINES      =  4
    MAX_LINE_CHARS = 16

    property text : String = "THANKS"
    property pixel_size : Int32 = 24
    property gap : Int32 = 4
    property letter_spacing : Int32 = 1
    property line_gap : Int32 = 1
    property shape : Shape = Shape::Circle
    property? ghosts : Bool = true

    def initialize
    end

    def glyph_lines : Array(Array(Char))
      StencilFont.lines(text)
    end

    def validate : Array(String)
      errors = [] of String
      lines = glyph_lines
      if lines.empty? || lines.all?(&.all?(' '))
        errors << "stencil `text` must contain at least one letter, digit, or symbol"
      end
      errors << "stencil `text` must be at most #{MAX_LINES} lines" if lines.size > MAX_LINES
      if lines.any? { |line| line.size > MAX_LINE_CHARS }
        errors << "stencil `text` must be at most #{MAX_LINE_CHARS} characters per line"
      end
      unknown = lines.flatten.reject { |char| StencilFont.supports?(char) }.uniq!
      unless unknown.empty?
        shown = unknown.first(3).map(&.to_s.inspect).join(", ")
        shown += ", …" if unknown.size > 3
        errors << "stencil `text` has unsupported characters: #{shown} (supported: #{StencilFont::ALPHABET})"
      end
      errors << "stencil `pixel_size` must be between 8 and 512" unless (8..512).includes?(pixel_size)
      errors << "stencil `gap` must be between 0 and 200" unless (0..200).includes?(gap)
      errors << "stencil `letter_spacing` must be between 0 and 8" unless (0..8).includes?(letter_spacing)
      errors << "stencil `line_gap` must be between 0 and 8" unless (0..8).includes?(line_gap)
      errors
    end
  end

  class SilhouetteConfig
    include YAML::Serializable
    include YAML::Serializable::Strict

    # A PNG, JPEG, GIF, WebP, or SVG in the repository, relative to its root.
    @[YAML::Field(converter: ContributorMural::Direct(String))]
    property image : String? = nil
    # Cells along the image's longer side; the shorter side follows its aspect.
    property resolution : Int32 = 24
    property pixel_size : Int32 = 20
    property gap : Int32 = 4
    property shape : Shape = Shape::Circle
    property? ghosts : Bool = true
    property ink : Ink = Ink::Auto
    # How much of a cell has to be ink for the cell to be part of the shape.
    @[YAML::Field(converter: ContributorMural::NumberConverter)]
    property threshold : Float64 = 0.5

    def initialize
    end

    # `image` has no default that could mean anything, so it is only required
    # when something is going to draw with it — the block is otherwise inert,
    # like every other style's.
    def validate(in_use : Bool) : Array(String)
      errors = [] of String
      if path = image
        validate_image(path, errors)
      elsif in_use
        errors << "silhouette needs an `image` — a PNG, JPEG, GIF, WebP, or SVG in the repository, " \
                  "e.g.\nsilhouette:\n  image: .github/logo.png"
      end
      errors << "silhouette `resolution` must be between 4 and 160" unless (4..160).includes?(resolution)
      errors << "silhouette `pixel_size` must be between 8 and 512" unless (8..512).includes?(pixel_size)
      errors << "silhouette `gap` must be between 0 and 200" unless (0..200).includes?(gap)
      errors << "silhouette `threshold` must be between 0.05 and 0.95" unless (0.05..0.95).includes?(threshold)
      errors
    end

    # A file, not a URL: the mural is committed on a schedule, and a picture
    # fetched from somewhere else could change or vanish between two runs
    # without anything in the repository having changed.
    private def validate_image(path : String, errors : Array(String)) : Nil
      if path.strip.empty?
        errors << "silhouette `image` must not be empty"
      elsif path.matches?(%r{\A([a-z][a-z0-9+.-]*://|data:)}i)
        errors << "silhouette `image` must be a file in the repository, not a URL: #{path}"
      elsif ContributorMural.outside_repository?(path)
        errors << "silhouette `image` must be relative to the repository: #{path}"
      elsif path.matches?(/[\x00-\x1f]/)
        errors << "silhouette `image` must not contain control characters: #{path.inspect}"
      end
    end
  end

  class ConstellationConfig
    include YAML::Serializable
    include YAML::Serializable::Strict

    property width : Int32 = 720
    property max_size : Int32 = 64
    property min_size : Int32 = 20
    property gap : Int32 = 12
    @[YAML::Field(converter: ContributorMural::NumberConverter)]
    property jitter : Float64 = 0.8
    property? lines : Bool = true
    property dust : Int32 = 4

    def initialize
    end

    def validate : Array(String)
      errors = [] of String
      errors << "constellation `width` must be between 64 and 8000" unless (64..8000).includes?(width)
      errors << "constellation `max_size` must be between 8 and 512" unless (8..512).includes?(max_size)
      errors << "constellation `min_size` must be between 8 and 512" unless (8..512).includes?(min_size)
      errors << "constellation `min_size` must not exceed `max_size`" if min_size > max_size
      errors << "constellation `width` must be >= `max_size` plus `gap`" if width < max_size + gap
      errors << "constellation `gap` must be between 0 and 200" unless (0..200).includes?(gap)
      errors << "constellation `jitter` must be between 0 and 1" unless (0.0..1.0).includes?(jitter)
      errors << "constellation `dust` must be between 0 and 32" unless (0..32).includes?(dust)
      errors
    end
  end

  class SkylineConfig
    include YAML::Serializable
    include YAML::Serializable::Strict

    # Room a building needs above its avatar: the roof band plus the inset that
    # keeps the picture off the parapet.
    HEADROOM = 20

    property width : Int32 = 800
    property avatar_size : Int32 = 48
    property min_height : Int32 = 96
    property max_height : Int32 = 220
    property gap : Int32 = 6
    property shape : Shape = Shape::Rounded
    property? windows : Bool = true
    property? show_names : Bool = false
    property truncate : Int32 = 10

    def initialize
    end

    def validate : Array(String)
      errors = [] of String
      errors << "skyline `width` must be between 64 and 8000" unless (64..8000).includes?(width)
      errors << "skyline `avatar_size` must be between 8 and 512" unless (8..512).includes?(avatar_size)
      errors << "skyline `min_height` must be between 28 and 1024" unless (28..1024).includes?(min_height)
      errors << "skyline `max_height` must be between 28 and 1024" unless (28..1024).includes?(max_height)
      errors << "skyline `min_height` must not exceed `max_height`" if min_height > max_height
      # The shortest tower still has to hold its avatar under the roof band.
      if min_height < avatar_size + HEADROOM
        errors << "skyline `min_height` must be at least `avatar_size` plus #{HEADROOM}"
      end
      errors << "skyline `gap` must be between 0 and 200" unless (0..200).includes?(gap)
      errors << "skyline `truncate` must be >= 0" if truncate < 0
      errors
    end
  end

  class MetroConfig
    include YAML::Serializable
    include YAML::Serializable::Strict

    property columns : Int32 = 6
    property station_size : Int32 = 56
    property line_width : Int32 = 8
    property gap : Int32 = 24
    # Split each section into one line per role, named after it — the people
    # who carry no role ride together on an unnamed line.
    property? role_lines : Bool = false
    # Interleave a section's lines so their routes cross one another, the way
    # a real network does. Only does anything where `role_lines` yields more
    # than one line.
    property? weave : Bool = false
    property? show_names : Bool = true
    property truncate : Int32 = 10

    def initialize
    end

    def validate : Array(String)
      errors = [] of String
      errors << "metro `columns` must be between 1 and 100" unless (1..100).includes?(columns)
      errors << "metro `station_size` must be between 8 and 512" unless (8..512).includes?(station_size)
      errors << "metro `line_width` must be between 2 and 64" unless (2..64).includes?(line_width)
      # A ring thicker than the avatar's radius swallows the face it frames.
      errors << "metro `line_width` must not exceed half of `station_size`" if line_width > station_size // 2
      errors << "metro `gap` must be between 0 and 200" unless (0..200).includes?(gap)
      # A woven rail passes midway between two station columns; the midpoint
      # clears the rings only when the gap funds it.
      if weave? && gap * 2 < line_width * 5
        errors << "metro `gap` must be at least 2.5 × `line_width` when `weave` is on"
      end
      errors << "metro `truncate` must be >= 0" if truncate < 0
      errors
    end
  end

  class PebbleConfig
    include YAML::Serializable
    include YAML::Serializable::Strict

    # The slab the pebbles are poured into, not a hard document width: the pack
    # can bulge past it, and the block that comes back is the bounding box.
    property width : Int32 = 720
    # Diameters, not radii — the top contributor's pebble and the bottom one's.
    property max_size : Int32 = 88
    property min_size : Int32 = 28
    # Clearance kept between two pebbles once they settle.
    property gap : Int32 = 6
    # How much of the slab the pebbles cover. Lower pours them out loose; higher
    # packs them tighter, up to the point where the crowd cannot be packed that
    # tightly at all, and then the pile loosens itself and takes the room it
    # needs — so this is the density asked for rather than the one guaranteed.
    @[YAML::Field(converter: ContributorMural::NumberConverter)]
    property density : Float64 = 0.7
    # How far off its lattice cell a pebble starts. It only sets where the
    # shaking begins — the pack finds its own arrangement from there — so this
    # loosens the rows rather than scattering the pile.
    @[YAML::Field(converter: ContributorMural::NumberConverter)]
    property jitter : Float64 = 0.6

    def initialize
    end

    def validate : Array(String)
      errors = [] of String
      errors << "pebble `width` must be between 64 and 8000" unless (64..8000).includes?(width)
      errors << "pebble `max_size` must be between 8 and 512" unless (8..512).includes?(max_size)
      errors << "pebble `min_size` must be between 8 and 512" unless (8..512).includes?(min_size)
      errors << "pebble `min_size` must not exceed `max_size`" if min_size > max_size
      # Narrower than a single pebble and the sideways pull has nothing left to
      # gather: the pile just runs off the slab it was poured into.
      errors << "pebble `width` must be at least `max_size` plus `gap`" if width < max_size + gap
      errors << "pebble `gap` must be between 0 and 200" unless (0..200).includes?(gap)
      errors << "pebble `density` must be between 0.2 and 0.9" unless (0.2..0.9).includes?(density)
      errors << "pebble `jitter` must be between 0 and 1" unless (0.0..1.0).includes?(jitter)
      errors
    end
  end

  class ThemeConfig
    include YAML::Serializable
    include YAML::Serializable::Strict

    # {light, dark} palette pairs.
    PRESETS = {
      "github" => {
        Palette.new("transparent", "#57606a", "#6e7781", "#24292f"),
        Palette.new("transparent", "#8b949e", "#7d8590", "#e6edf3"),
      },
      "midnight" => {
        Palette.new("#0b1021", "#8f9bb3", "#5c6784", "#dfe6f3"),
        Palette.new("#0b1021", "#8f9bb3", "#5c6784", "#dfe6f3"),
      },
      "paper" => {
        Palette.new("#faf8f2", "#6f6857", "#a39a86", "#3d3629"),
        Palette.new("#221f1a", "#a89f8d", "#7d7666", "#ece5d8"),
      },
      "mono" => {
        Palette.new("#ffffff", "#444444", "#888888", "#000000"),
        Palette.new("#000000", "#bbbbbb", "#777777", "#ffffff"),
      },
    }

    # Colors land in a <style> block, so restrict them to a safe subset.
    SAFE_COLOR = /\A[#a-zA-Z0-9(),.%\- ]+\z/

    property preset : String = "github"
    property mode : ThemeMode = ThemeMode::Auto
    @[YAML::Field(converter: ContributorMural::Direct(String))]
    property background : String? = nil
    @[YAML::Field(converter: ContributorMural::Direct(String))]
    property label_color : String? = nil
    @[YAML::Field(converter: ContributorMural::Direct(String))]
    property role_color : String? = nil
    @[YAML::Field(converter: ContributorMural::Direct(String))]
    property title_color : String? = nil
    property dark : PaletteOverride = PaletteOverride.new
    property font_family : String = "-apple-system, 'Segoe UI', Helvetica, Arial, sans-serif"

    def initialize
    end

    def light_palette : Palette
      base = PRESETS[preset]?.try(&.first) || PRESETS["github"].first
      Palette.new(
        background: background || base.background,
        label_color: label_color || base.label_color,
        role_color: role_color || base.role_color,
        title_color: title_color || base.title_color,
      )
    end

    def dark_palette : Palette
      base = PRESETS[preset]?.try(&.last) || PRESETS["github"].last
      Palette.new(
        background: dark.background || base.background,
        label_color: dark.label_color || base.label_color,
        role_color: dark.role_color || base.role_color,
        title_color: dark.title_color || base.title_color,
      )
    end

    def validate : Array(String)
      errors = [] of String
      unless PRESETS.has_key?(preset)
        errors << "unknown theme `preset`: #{preset} (known: #{PRESETS.keys.join(", ")})"
      end
      {light_palette, dark_palette}.each do |palette|
        {palette.background, palette.label_color, palette.role_color, palette.title_color}.each do |color|
          errors << "theme color contains unsafe characters: #{color.inspect}" unless color.matches?(SAFE_COLOR)
        end
      end
      errors.uniq
    end
  end
end
