module Garnet::CodeEditor
  # Collapsible project file navigator tree built on Garnet UI.
  # Shown in the left sidebar whenever the Code pane is selected.
  class FileNavigator
    alias U = Garnet::UI
    alias L = Garnet::Layout

    private IGNORED_ENTRIES = Set{"node_modules", ".git", ".DS_Store", ".crystal", "bin"}
    private CHEVRON_RIGHT   = Garnet::Vector::Path.build do |path|
      path.move_to(0, 0)
      path.line_to(7, 4)
      path.line_to(0, 8)
      path.close
    end
    private CHEVRON_DOWN = Garnet::Vector::Path.build do |path|
      path.move_to(0, 1)
      path.line_to(8, 1)
      path.line_to(4, 7)
      path.close
    end
    private SIDEBAR_LEFT_OPEN = Garnet::Vector::Path.build do |path|
      path.move_to(0, 0); path.line_to(14, 0); path.line_to(14, 12); path.line_to(0, 12); path.close
      path.move_to(6, 2); path.line_to(6, 10); path.line_to(12, 10); path.line_to(12, 2); path.close
    end

    private record TreeRow, path : String, name : String, depth : Int32, directory : Bool

    getter entity : Entity
    getter root_dir : String
    getter active_path : String? = nil

    property allow_images : Bool = true
    property on_open_file : Proc(String, Nil)?

    @font : Garnet::Text::FontFamily
    @theme : SyntaxTheme
    @filter : U::TextField
    @filtered = ""
    @expanded = Set(String).new
    @list : Entity
    @sidebar_collapsed : Garnet::Signals::State(Bool)?

    def initialize(@root_dir : String, @font : Garnet::Text::FontFamily,
                   @theme : SyntaxTheme = SyntaxTheme.zed_one_dark,
                   @sidebar_collapsed : Garnet::Signals::State(Bool)? = nil)
      @root_dir = File.expand_path(@root_dir)
      @expanded.add(@root_dir)

      @entity = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :column, grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32),
        clip: true, rounded_clip: false))

      header = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, height: L::Length.points(36_f32),
          padding: 3_f32, gap: 4_f32, align: :center, shrink: 0_f32),
        clip: true, rounded_clip: false))
      header << U::BoxStyle.new(fill: @theme.gutter_background, bottom: U::Border.new(1_f32, @theme.gutter_border))

      if collapsed_state = @sidebar_collapsed
        toggle_btn = U::Widgets.button(style: U::Style.new(
          layout: L::Style.new(width: L::Length.points(26_f32), height: L::Length.points(26_f32),
            padding: 6_f32, shrink: 0_f32),
          clip: true, rounded_clip: false))
        toggle_btn << U::Icon.new(SIDEBAR_LEFT_OPEN, @theme.gutter_active_foreground)
        toggle_btn << U::Semantics.new(:button, "Collapse Files", test_id: "toggle:files")
        toggle_btn << U::CursorHint.new(:hand)
        tstate = toggle_btn[U::Interactive].state
        tscope = U::Scope.new
        toggle_btn << U::Retained.new(tscope)
        tappearance = Garnet::Signals::Computed(Tuple(Bool, Bool)).new { {tstate.hovered.get, tstate.pressed.get} }
        tscope.bind(tappearance) do |(hovered, pressed)|
          fill = pressed ? @theme.popup_selected : (hovered ? @theme.active_line : nil)
          toggle_btn << U::BoxStyle.new(fill: fill, radius: 4_f32) unless toggle_btn.dead?
        end
        tstate.on(:click) do |event|
          event.defer { collapsed_state.set(true); nil }
        end
        header << toggle_btn
      end

      header << U::Widgets.label(U::Label.new("FILES", @font, 11_f32, @theme.gutter_active_foreground),
        U::Style.new(layout: L::Style.new(grow: 1_f32, min_width: 0_f32, basis: 0_f32, padding: 3_f32),
          clip: true, rounded_clip: false))
      refresh_btn = U::Widgets.button(U::Label.new("Refresh", @font, 11.5_f32, @theme.foreground),
        U::Style.new(layout: L::Style.new(height: L::Length.points(24_f32), padding: 4_f32, shrink: 0_f32),
          clip: true, rounded_clip: false))
      refresh_btn << U::BoxStyle.new(fill: @theme.active_line, radius: 4_f32, border: U::Border.new(1_f32, @theme.gutter_border))
      refresh_btn << U::CursorHint.new(:hand)
      refresh_btn << U::Semantics.new(:button, "Refresh files", test_id: "file-nav-refresh")
      refresh_btn[U::Interactive].state.on(:click) do |event|
        event.defer { rebuild; nil }
      end
      header << refresh_btn
      @entity << header

      body = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :column, grow: 1_f32, min_width: 0_f32, min_height: 0_f32,
          basis: 0_f32, padding: 6_f32, gap: 6_f32),
        clip: true, rounded_clip: false))

      @filter = U::TextField.new("", @font, 12.5_f32)
      filter_node = U::Widgets.text_field(@filter, U::Style.new(
        layout: L::Style.new(height: L::Length.points(28_f32), padding: 5_f32, shrink: 0_f32),
        clip: true, rounded_clip: false))
      filter_node << U::BoxStyle.new(fill: @theme.gutter_background, radius: 4_f32, border: U::Border.new(1_f32, @theme.gutter_border))
      filter_node << U::Semantics.new(:text_field, "Filter files", test_id: "file-nav-filter")
      body << filter_node

      @list = U::Widgets.scroll_view(L::Style.new(direction: :column, grow: 1_f32, min_width: 0_f32,
        min_height: 0_f32, basis: 0_f32, gap: 1_f32))
      body << @list
      @entity << body

      rebuild
    end

    def active_path=(path : String?) : Nil
      norm = path ? File.expand_path(path) : nil
      return if @active_path == norm
      @active_path = norm
      if norm && norm.starts_with?(@root_dir)
        dir = File.dirname(norm)
        while dir.starts_with?(@root_dir) && dir != @root_dir
          @expanded.add(dir)
          parent = File.dirname(dir)
          break if parent == dir
          dir = parent
        end
      end
      rebuild
    end

    def sync_filter : Nil
      if @filtered != @filter.buffer.text
        @filtered = @filter.buffer.text
        rebuild
      end
    end

    def toggle_directory(path : String) : Nil
      if @expanded.includes?(path)
        @expanded.delete(path)
      else
        @expanded.add(path)
      end
      rebuild
    end

    def rebuild : Nil
      @list.children.to_a.each &.kill!
      rows = [] of TreeRow
      query = @filter.buffer.text.strip.downcase
      if query.empty?
        collect_tree(@root_dir, 0, rows)
      else
        collect_filtered(@root_dir, query, rows)
      end

      if rows.empty?
        empty_lbl = U::Widgets.label(U::Label.new("No matching files", @font, 12_f32, @theme.gutter_foreground),
          U::Style.new(layout: L::Style.new(padding: 6_f32), clip: true, rounded_clip: false))
        @list << empty_lbl
        return
      end

      rows.each do |row|
        kind = row.directory ? FileKind::Text : FileKind.classify(row.path)
        selectable = row.directory || kind.text? || (@allow_images && kind.image?)
        selected = !row.directory && selectable && @active_path == row.path
        indent = row.depth * 14_f32
        btn = U::Widgets.panel(U::Style.new(
          layout: L::Style.new(direction: :row, height: L::Length.points(25_f32),
            padding: 4_f32, gap: 6_f32, align: :center, shrink: 0_f32),
          clip: true, rounded_clip: false))
        if selectable
          btn << U::Interactive.new
          btn << U::CursorHint.new(:hand)
        end
        btn << U::BoxStyle.new(fill: selected ? @theme.popup_selected : nil, radius: 4_f32)

        rel = relative_path(row.path)
        btn << U::Semantics.new(:tree_item, row.name, test_id: "file-nav:#{rel}")

        if indent > 0_f32
          btn << U::Widgets.panel(U::Style.new(
            layout: L::Style.new(width: L::Length.points(indent), height: L::Length.points(1_f32), shrink: 0_f32),
            clip: false, rounded_clip: false))
        end

        if row.directory
          open = @expanded.includes?(row.path)
          chev = U::Widgets.panel(U::Style.new(
            layout: L::Style.new(width: L::Length.points(10_f32), height: L::Length.points(10_f32),
              padding: 1_f32, shrink: 0_f32),
            clip: false, rounded_clip: false))
          chev << U::Icon.new(open ? CHEVRON_DOWN : CHEVRON_RIGHT, @theme.gutter_active_foreground)
          btn << chev
          btn << U::Widgets.label(U::Label.new(row.name, @font, 12.5_f32, @theme.foreground),
            U::Style.new(layout: L::Style.new(grow: 1_f32, min_width: 0_f32, basis: 0_f32), clip: true, rounded_clip: false))
        else
          dot_color = selectable ? file_color(row.name) : @theme.gutter_foreground
          dot = U::Widgets.panel(U::Style.new(
            layout: L::Style.new(width: L::Length.points(6_f32), height: L::Length.points(6_f32), shrink: 0_f32),
            clip: false, rounded_clip: false))
          dot << U::BoxStyle.new(fill: dot_color, radius: 3_f32)
          btn << dot
          color = if !selectable
                    @theme.gutter_foreground
                  elsif selected
                    Garnet::Color::WHITE
                  else
                    @theme.foreground
                  end
          btn << U::Widgets.label(U::Label.new(row.name, @font, 12.5_f32, color),
            U::Style.new(layout: L::Style.new(grow: 1_f32, min_width: 0_f32, basis: 0_f32), clip: true, rounded_clip: false))
        end

        if selectable
          state = btn[U::Interactive].state
          scope = U::Scope.new
          btn << U::Retained.new(scope)
          scope.bind(state.hovered) do |hovered|
            unless btn.dead?
              fill = selected ? @theme.popup_selected : (hovered ? @theme.active_line : nil)
              btn << U::BoxStyle.new(fill: fill, radius: 4_f32)
            end
          end

          path = row.path
          is_dir = row.directory
          state.on(:click) do |event|
            event.defer do
              if is_dir
                toggle_directory(path)
              else
                @active_path = path
                rebuild
                @on_open_file.try &.call(path)
              end
              nil
            end
          end
        end

        @list << btn
      end
    end

    private def collect_tree(dir : String, depth : Int32, out_rows : Array(TreeRow)) : Nil
      return if out_rows.size >= 400 || depth > 8 || !Dir.exists?(dir)
      dirs = [] of Tuple(String, String)
      files = [] of Tuple(String, String)
      Dir.each_child(dir) do |entry|
        next if IGNORED_ENTRIES.includes?(entry) || entry.starts_with?('.')
        full = File.join(dir, entry)
        if File.directory?(full)
          dirs << {entry, full}
        else
          files << {entry, full}
        end
      end
      dirs.sort_by!(&.[0].downcase)
      files.sort_by!(&.[0].downcase)

      dirs.each do |(name, full)|
        out_rows << TreeRow.new(full, name, depth, true)
        if @expanded.includes?(full)
          collect_tree(full, depth + 1, out_rows)
        end
      end
      files.each do |(name, full)|
        out_rows << TreeRow.new(full, name, depth, false)
      end
    rescue
    end

    private def collect_filtered(dir : String, query : String, out_rows : Array(TreeRow)) : Nil
      return if out_rows.size >= 150 || !Dir.exists?(dir)
      entries = Dir.children(dir).sort_by(&.downcase)
      entries.each do |entry|
        break if out_rows.size >= 150
        next if IGNORED_ENTRIES.includes?(entry) || entry.starts_with?('.')
        full = File.join(dir, entry)
        if File.directory?(full)
          collect_filtered(full, query, out_rows)
        elsif entry.downcase.includes?(query)
          rel = relative_path(full)
          out_rows << TreeRow.new(full, rel, 0, false)
        end
      end
    rescue
    end

    # *full* relative to the root, with `/` separators on every platform so
    # row labels and test ids read the same on Windows.
    private def relative_path(full : String) : String
      Path[full.lchop(@root_dir)].to_posix.to_s.lchop('/')
    end

    private def file_color(name : String) : Garnet::Color
      base = name.downcase
      return @theme.color_for("string") if base == "build" || base.starts_with?("build-")
      case File.extname(base)
      when ".cr", ".ecr" then @theme.color_for("function")
      when ".glsl", ".vert", ".frag", ".comp", ".geom", ".tesc", ".tese"
        @theme.color_for("property")
      when ".json", ".gltf" then @theme.color_for("type")
      when ".yml", ".yaml", ".toml", ".lock"
        @theme.color_for("operator")
      when ".svg", ".xml", ".plist"
        @theme.color_for("keyword")
      when ".md", ".markdown", ".sh", ".bash", ".zsh", ".txt"
        @theme.color_for("string")
      when ".png", ".jpg"
        @theme.color_for("constant")
      else @theme.gutter_active_foreground
      end
    end
  end
end
