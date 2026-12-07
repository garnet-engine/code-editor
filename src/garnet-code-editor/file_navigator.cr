module Garnet::CodeEditor
  # Collapsible project file navigator tree built on Garnet UI.
  # Shown in the left sidebar whenever the Code pane is selected.
  class FileNavigator
    alias U = Garnet::UI
    alias L = Garnet::Layout

    private WATCH_INTERVAL  = 500.milliseconds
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
    @collapsible : Bool
    @last_watch_check : Time::Instant = Time.instant
    @watched_dirs = {} of String => Tuple(Time, Int32)

    def initialize(@root_dir : String, @font : Garnet::Text::FontFamily,
                   @theme : SyntaxTheme = SyntaxTheme.zed_one_dark,
                   @collapsible : Bool = false)
      @root_dir = File.expand_path(@root_dir)
      @expanded.add(@root_dir)

      @entity = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :column, grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32),
        clip: true, rounded_clip: false))
      @entity << U::BoxStyle.new(fill: @theme.sidebar_background)

      header = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, height: L::Length.points(36_f32),
          padding: 3_f32, gap: 3_f32, align: :center, shrink: 0_f32),
        clip: true, rounded_clip: false))
      header << U::BoxStyle.new(fill: @theme.sidebar_header, bottom: U::Border.new(1_f32, @theme.sidebar_border))

      if @collapsible
        toggle_btn = U::Widgets.button(style: U::Style.new(
          layout: L::Style.new(width: L::Length.points(26_f32), height: L::Length.points(26_f32),
            padding: 6_f32, shrink: 0_f32),
          clip: true, rounded_clip: false))
        toggle_btn << U::Icon.new(SIDEBAR_LEFT_OPEN, @theme.gutter_active_foreground)
        toggle_btn << U::Semantics.new(:button, "Collapse Files", test_id: "toggle:files")
        toggle_btn << U::CursorHint.new(:hand)
        tstate = toggle_btn[U::Interactive].state
        theme = @theme
        toggle_btn << U::Bind.apply(-> { {tstate.hovered?, tstate.pressed?} }, -> { tstate.revision }) do |node, (hovered, pressed)|
          fill = pressed ? theme.sidebar_border : (hovered ? theme.sidebar_background : nil)
          node << U::BoxStyle.new(fill: fill, radius: 4_f32)
        end
        sidebar = @entity
        # Collapsing marks this navigator `Collapsed`; a `Widgets.split_pane`
        # showing it collapses that side, and `CodePane` (given this
        # entity as its sidebar) shows an expand button.
        tstate.on(:click) do |event|
          event.defer { sidebar << U::Collapsed.new; nil }
        end
        header << toggle_btn
      end

      files_tab = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(height: L::Length.points(30_f32), padding: 5_f32,
          align: :center, justify: :center, shrink: 0_f32),
        clip: true, rounded_clip: false))
      files_tab << U::BoxStyle.new(fill: @theme.sidebar_background, bottom: U::Border.new(2_f32, @theme.tab_accent))
      files_tab << U::Semantics.new(:tab, "Files", test_id: "code-files-tab")
      files_tab << U::Widgets.label(U::Label.new("Files", @font, 14_f32, @theme.foreground),
        U::Style.new(layout: L::Style.new(shrink: 0_f32), clip: true, rounded_clip: false))
      header << files_tab
      @entity << header

      body = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :column, grow: 1_f32, min_width: 0_f32, min_height: 0_f32,
          basis: 0_f32, padding: 6_f32, gap: 6_f32),
        clip: true, rounded_clip: false))

      @filter = U::TextField.new("", @font, 12.5_f32)
      filter_box = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, align: :center, height: L::Length.points(28_f32),
          padding: 3_f32, gap: 2_f32, shrink: 0_f32),
        clip: true, rounded_clip: false))
      filter_box << U::BoxStyle.new(fill: @theme.sidebar_header, radius: 4_f32, border: U::Border.new(1_f32, @theme.sidebar_border))
      filter_node = U::Widgets.text_field(@filter, U::Style.new(
        layout: L::Style.new(grow: 1_f32, min_width: 0_f32, basis: 0_f32,
          height: L::Length.points(22_f32), padding: 2_f32),
        clip: true, rounded_clip: false))
      filter_node << U::Semantics.new(:text_field, "Filter files", test_id: "file-nav-filter")
      filter_box << filter_node

      clear_btn = U::Widgets.button(style: U::Style.new(
        layout: L::Style.new(width: L::Length.points(20_f32), height: L::Length.points(20_f32),
          align: :center, justify: :center, shrink: 0_f32),
        clip: true, rounded_clip: false))
      clear_btn << U::CursorHint.new(:hand)
      clear_btn << U::Semantics.new(:button, "Clear filter", test_id: "file-nav-clear")
      clear_icon = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(width: L::Length.points(8_f32), height: L::Length.points(8_f32), shrink: 0_f32)))
      clear_icon << U::Icon.new(FileIcons::CLEAR_X, @theme.gutter_active_foreground)
      clear_btn << clear_icon
      filter_ref = @filter
      cstate = clear_btn[U::Interactive].state
      ctheme = @theme
      clear_btn << U::Bind.apply(-> { {!filter_ref.buffer.text.empty?, cstate.hovered?} }) do |node, (visible, hovered)|
        node << node[U::Style].with_display(visible)
        node << U::BoxStyle.new(fill: hovered ? ctheme.active_line : nil, radius: 3_f32)
      end
      cstate.on(:click) do |event|
        event.defer do
          @filter.buffer.replace_all("")
          sync_filter
          nil
        end
      end
      filter_box << clear_btn
      body << filter_box

      @list = U::Widgets.scroll_view(L::Style.new(direction: :column, grow: 1_f32, min_width: 0_f32,
        min_height: 0_f32, basis: 0_f32, gap: 1_f32))
      wire_tree_background_menu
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
        return
      end
      poll_watched_directories
    end

    # Checks open directories for added, removed, or renamed entries and
    # rebuilds the file tree automatically when anything changed.
    def poll_watched_directories(now : Time::Instant = Time.instant, *, force : Bool = false) : Bool
      return false if !force && (now - @last_watch_check) < WATCH_INTERVAL
      @last_watch_check = now
      current = capture_watched_dirs
      return false if current == @watched_dirs
      rebuild
      true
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
      @watched_dirs = capture_watched_dirs
      @last_watch_check = Time.instant
      @list.children.to_a.each &.kill!
      rows = [] of TreeRow
      query = @filter.buffer.text.strip.downcase
      if query.empty?
        collect_tree(@root_dir, 0, rows)
      else
        collect_filtered(@root_dir, query, rows)
      end

      if root_inline = inline_create_row(@root_dir, 0)
        @list << root_inline
      end

      if rows.empty? && @inline_action.none?
        empty_lbl = U::Widgets.label(U::Label.new("No matching files", @font, 12_f32, @theme.gutter_foreground),
          U::Style.new(layout: L::Style.new(padding: 6_f32), clip: true, rounded_clip: false))
        @list << empty_lbl
        return
      end

      rows.each do |row|
        if rename_row = inline_rename_row?(row)
          @list << rename_row
          next
        end
        kind = row.directory ? FileKind::Text : FileKind.classify(row.path)
        selectable = row.directory || kind.text? || (@allow_images && kind.image?)
        selected = !row.directory && selectable && @active_path == row.path
        indent = row.depth * 14_f32
        btn = U::Widgets.panel(U::Style.new(
          layout: L::Style.new(direction: :row, height: L::Length.points(25_f32),
            padding: 4_f32, gap: 6_f32, align: :center, shrink: 0_f32),
          clip: true, rounded_clip: false))
        btn << U::Interactive.new
        btn << U::CursorHint.new(:hand) if selectable
        btn << U::BoxStyle.new(fill: selected ? @theme.popup_selected : nil, radius: 4_f32)
        wire_row_context_menu(btn, row, selectable)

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
          folder_spec = FileIcons.folder(open)
          folder_icon = U::Widgets.panel(U::Style.new(
            layout: L::Style.new(width: L::Length.points(14_f32), height: L::Length.points(14_f32), shrink: 0_f32),
            clip: false, rounded_clip: false))
          folder_icon << U::Icon.new(folder_spec.path, folder_spec.color)
          btn << folder_icon
          btn << U::Widgets.label(U::Label.new(row.name, @font, 12.5_f32, @theme.foreground),
            U::Style.new(layout: L::Style.new(grow: 1_f32, min_width: 0_f32, basis: 0_f32), clip: true, rounded_clip: false))
        else
          spec = FileIcons.for_path(row.path)
          icon_color = selectable ? spec.color : @theme.gutter_foreground
          icon_box = U::Widgets.panel(U::Style.new(
            layout: L::Style.new(width: L::Length.points(14_f32), height: L::Length.points(14_f32), shrink: 0_f32),
            clip: false, rounded_clip: false))
          icon_box << U::Icon.new(spec.path, icon_color)
          btn << icon_box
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
          theme = @theme
          btn << U::Bind.apply(-> { state.hovered? }, -> { state.revision }) do |node, hovered|
            fill = selected ? theme.popup_selected : (hovered ? theme.active_line : nil)
            node << U::BoxStyle.new(fill: fill, radius: 4_f32)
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
        if row.directory && @expanded.includes?(row.path)
          if child_inline = inline_create_row(row.path, row.depth + 1)
            @list << child_inline
          end
        end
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

    private def capture_watched_dirs : Hash(String, Tuple(Time, Int32))
      state = {} of String => Tuple(Time, Int32)
      @expanded.each do |dir|
        next unless Dir.exists?(dir)
        if sig = directory_signature(dir)
          state[dir] = sig
        end
      end
      state
    end

    private def directory_signature(dir : String) : Tuple(Time, Int32)?
      info = File.info(dir)
      count = 0
      Dir.each_child(dir) do |entry|
        next if IGNORED_ENTRIES.includes?(entry) || entry.starts_with?('.')
        count += 1
      end
      {info.modification_time, count}
    rescue
      nil
    end

    # *full* relative to the root, with `/` separators on every platform so
    # row labels and test ids read the same on Windows.
    private def relative_path(full : String) : String
      Path[full.lchop(@root_dir)].to_posix.to_s.lchop('/')
    end
  end
end
