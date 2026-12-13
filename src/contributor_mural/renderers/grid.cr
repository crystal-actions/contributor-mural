module ContributorMural::Renderers
  # Classic avatar wall: fixed-size avatars in rows, optional name labels and
  # a smaller role line beneath them.
  class Grid < Renderer
    LABEL_HEIGHT = 18
    ROLE_HEIGHT  = 14
    CLIP_ID      = "avatar-clip"

    # Anyone whose label reaches the document, whether or not their avatar has
    # been fetched yet. Both carry the two fields a label is made of.
    private alias Labelled = ResolvedUser | EmbeddedUser

    # Half of how far the widest label in the whole document sticks out past
    # its cell, measured once over everyone.
    @gutter = 0.0

    def prepare(users : Array(ResolvedUser)) : Nil
      @gutter = overhang(users)
    end

    def fetch_size(user : ResolvedUser) : Int32
      @config.grid.avatar_size * 2
    end

    # The title sits at the margin, which is where the widest label's own left
    # edge lands — the gutter is exactly the room that label needs.
    protected def title_inset : Float64
      @config.grid.margin.to_f
    end

    protected def defs(io : String::Builder) : Nil
      shape_clip(io, CLIP_ID, @config.grid.shape)
    end

    private def dimensions(count : Int32) : {Int32, Int32}
      cols = @config.grid.columns_for(count)
      {cols, (count + cols - 1) // cols}
    end

    protected def block_size(users : Array(EmbeddedUser)) : {Float64, Float64}
      grid = @config.grid
      cols, rows = dimensions(users.size)
      cell_h = grid.avatar_size + label_height(users)
      width = cols * grid.avatar_size + (cols - 1) * spacing(users) + 2 * grid.margin
      height = rows * cell_h + (rows + 1) * grid.margin
      # Labels are centered on their cell and may be wider than the avatar, so
      # the block gets a gutter on both sides for the overhang.
      {width + 2 * gutter_for(users), height.to_f}
    end

    protected def draw_block(io : String::Builder, users : Array(EmbeddedUser), y_offset : Float64) : Nil
      grid = @config.grid
      cell_w = grid.avatar_size
      cell_h = grid.avatar_size + label_height(users)
      clipped = !grid.shape.square?
      gutter = gutter_for(users)
      spacing = spacing(users)

      each_cell(users) do |user, row, col|
        x = gutter + grid.margin + col * (cell_w + spacing)
        y = grid.margin + row * (cell_h + grid.margin) + y_offset

        linked(io, user) do
          avatar(io, user, x, y, grid.avatar_size, grid.avatar_size, clipped ? CLIP_ID : nil)
          if grid.show_names?
            center = x + cell_w / 2
            label(io, name_label(user), center, y + grid.avatar_size + 13)
            if role = role_label(user)
              io << %(    <text x="#{SVG.num(center)}" y="#{SVG.num(y + grid.avatar_size + 26)}" text-anchor="middle" font-family="#{SVG.escape(theme.font_family)}" font-size="9" #{role_paint}>#{SVG.escape(role)}</text>\n)
            end
          end
        end
      end
    end

    # Auto rows share the empty cells, one per row at the bottom. A fixed
    # column count still puts all the empty cells in the last row.
    private def each_cell(users : Array(EmbeddedUser), & : EmbeddedUser, Int32, Int32 ->) : Nil
      cols, rows = dimensions(users.size)
      short_rows = @config.grid.columns.auto? ? rows * cols - users.size : 0
      index = 0
      rows.times do |row|
        width = row < rows - short_rows ? cols : cols - 1
        Math.min(width, users.size - index).times do |col|
          yield users[index], row, col
          index += 1
        end
      end
    end

    private def name_label(user : Labelled) : String
      truncate(user.name, @config.grid.truncate)
    end

    # Roles get a little more room than names; `truncate: 0` disables both.
    private def role_label(user : Labelled) : String?
      role = user.role
      return unless role
      limit = @config.grid.truncate
      truncate(role, limit <= 0 ? 0 : limit + 4)
    end

    # The gutter this section is drawn with.
    #
    # Labels are centred on their cell and can be wider than it, so a block
    # takes an inset on both sides for the overhang. Measured per section, the
    # inset differed between sections, and a group of short names started its
    # avatars tens of pixels left of the group above it — one wall, with its
    # columns visibly out of true wherever one group had longer names than
    # another. `prepare` measures the overhang across the whole document, and
    # every section is drawn with that.
    #
    # A section can never need more than the document does, so the section's own
    # figure only matters to a caller that renders without `prepare` — where it
    # keeps labels inside the canvas rather than letting them run off it.
    private def gutter_for(users : Array(EmbeddedUser)) : Float64
      Math.max(@gutter, overhang(users))
    end

    # Between two columns: the margin, or as much as two neighbouring labels
    # overhang their cells. Only the outer edges used to pay for the overhang,
    # so with 48px avatars two twelve-character names ran into each other.
    private def spacing(users : Array(EmbeddedUser)) : Float64
      Math.max(@config.grid.margin.to_f, 2 * gutter_for(users))
    end

    private def overhang(users : Array(Labelled)) : Float64
      grid = @config.grid
      return 0.0 unless grid.show_names?

      widest = users.max_of? do |user|
        name_width = text_width(name_label(user), 11.0)
        role_width = (role = role_label(user)) ? text_width(role, 9.0) : 0.0
        Math.max(name_width, role_width)
      end
      return 0.0 unless widest
      Math.max(widest - grid.avatar_size, 0.0) / 2
    end

    # Sections where at least one member has a role get a taller label area.
    private def label_height(users : Array(EmbeddedUser)) : Int32
      grid = @config.grid
      return 0 unless grid.show_names?
      LABEL_HEIGHT + (users.any?(&.role) ? ROLE_HEIGHT : 0)
    end
  end
end
