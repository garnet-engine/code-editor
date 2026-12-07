module Garnet::CodeEditor
  # Tabbed right-side utility panel for the Code mode (Diagnostics today,
  # extensible to Debugger and additional tool tabs via `#add_tab`).
  class CodeSidePanel
    alias U = Garnet::UI
    alias L = Garnet::Layout
    alias Entity = Garnet::Entity

    private SIDEBAR_RIGHT_OPEN = Garnet::Vector::Path.build do |path|
      path.move_to(0, 0); path.line_to(14, 0); path.line_to(14, 12); path.line_to(0, 12); path.close
      path.move_to(2, 2); path.line_to(2, 10); path.line_to(8, 10); path.line_to(8, 2); path.close
    end

    private record TabDef, id : String, title : String, content : Entity

    getter entity : Entity
    getter active_tab_id : String? = nil
    property on_close : Proc(Nil)? = nil

    @font : Garnet::Text::FontFamily
    @theme : SyntaxTheme
    @tab_bar : Entity
    @tabs_row : Entity
    @body : Entity
    @tabs = [] of TabDef
    @badges = {} of String => String

    def initialize(@font : Garnet::Text::FontFamily, @theme : SyntaxTheme = SyntaxTheme.zed_one_dark)
      @entity = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :column, grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32),
        clip: true, rounded_clip: false))
      @entity << U::BoxStyle.new(fill: @theme.sidebar_background, left: U::Border.new(1_f32, @theme.sidebar_border))

      @tab_bar = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, height: L::Length.points(36_f32),
          padding: 3_f32, gap: 3_f32, align: :center, shrink: 0_f32),
        clip: true, rounded_clip: false))
      @tab_bar << U::BoxStyle.new(fill: @theme.sidebar_header, bottom: U::Border.new(1_f32, @theme.sidebar_border))

      @tabs_row = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, grow: 1_f32, min_width: 0_f32, basis: 0_f32,
          height: L::Length.points(30_f32), gap: 3_f32, align: :center),
        clip: true, rounded_clip: false))
      @tab_bar << @tabs_row

      close_btn = U::Widgets.button(style: U::Style.new(
        layout: L::Style.new(width: L::Length.points(26_f32), height: L::Length.points(26_f32),
          padding: 6_f32, shrink: 0_f32),
        clip: true, rounded_clip: false))
      close_btn << U::Icon.new(SIDEBAR_RIGHT_OPEN, @theme.gutter_active_foreground)
      close_btn << U::Semantics.new(:button, "Collapse Diagnostics", test_id: "code-side-panel-close")
      close_btn << U::CursorHint.new(:hand)
      cstate = close_btn[U::Interactive].state
      theme = @theme
      U.bind(close_btn, U::Bind.apply(-> { {cstate.hovered?, cstate.pressed?} }, -> { cstate.revision }) do |node, (hovered, pressed)|
        fill = pressed ? theme.popup_selected : (hovered ? theme.active_line : nil)
        node << U::BoxStyle.new(fill: fill, radius: 4_f32)
      end)
      cstate.on(:click) do |event|
        event.defer { @on_close.try &.call; nil }
      end
      @tab_bar << close_btn

      @body = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :column, grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32),
        clip: true, rounded_clip: false))

      @entity << @tab_bar
      @entity << @body
    end

    def add_tab(id : String, title : String, content : Entity) : Nil
      @tabs << TabDef.new(id, title, content)
      @body << content
      if @active_tab_id.nil?
        @active_tab_id = id
      end
      sync_tab_visibility
      rebuild_tab_bar
    end

    def select_tab(id : String) : Bool
      return false unless @tabs.any? { |t| t.id == id }
      return true if @active_tab_id == id
      @active_tab_id = id
      sync_tab_visibility
      rebuild_tab_bar
      true
    end

    def set_tab_badge(id : String, badge : String?) : Nil
      if badge && !badge.empty?
        return if @badges[id]? == badge
        @badges[id] = badge
      else
        return unless @badges.delete(id)
      end
      rebuild_tab_bar
    end

    def tab_ids : Array(String)
      @tabs.map(&.id)
    end

    private def sync_tab_visibility : Nil
      @tabs.each do |tab|
        next if tab.content.dead?
        tab.content << tab.content[U::Style].with_display(tab.id == @active_tab_id)
      end
    end

    private def rebuild_tab_bar : Nil
      @tabs_row.children.to_a.each &.kill!
      @tabs.each do |tab|
        active = tab.id == @active_tab_id
        badge = @badges[tab.id]?
        label_text = badge ? "#{tab.title} (#{badge})" : tab.title
        fg = active ? @theme.foreground : @theme.gutter_active_foreground
        btn = U::Widgets.button(U::Label.new(label_text, @font, 14_f32, fg),
          U::Style.new(layout: L::Style.new(height: L::Length.points(30_f32), padding: 5_f32,
            align: :center, justify: :center, shrink: 0_f32), clip: true, rounded_clip: false))
        btn << U::Semantics.new(:tab, tab.title, test_id: "code-side-tab:#{tab.id}")
        btn << U::CursorHint.new(:hand)
        state = btn[U::Interactive].state
        theme = @theme
        U.bind(btn, U::Bind.apply(-> { {state.hovered?, state.pressed?} }, -> { state.revision }) do |node, (hovered, pressed)|
          fill = if active
                   theme.sidebar_background
                 elsif pressed
                   theme.sidebar_border
                 elsif hovered
                   theme.sidebar_background
                 else
                   nil
                 end
          bottom = active ? U::Border.new(2_f32, theme.tab_accent) : nil
          node << U::BoxStyle.new(fill: fill, bottom: bottom)
        end)
        tab_id = tab.id
        state.on(:click) do |event|
          event.defer { select_tab(tab_id); nil }
        end
        @tabs_row << btn
      end
    end
  end

  # Scrollable diagnostics browser listing errors, warnings, and lint issues
  # from LSP and `CodeLinter`, with severity/scope filters and click-to-jump.
  class DiagnosticsPanel
    alias U = Garnet::UI
    alias L = Garnet::Layout
    alias Entity = Garnet::Entity

    enum Scope
      Project
      CurrentFile
    end

    enum SeverityFilter
      All
      Errors
      Warnings
    end

    getter entity : Entity
    getter scope : Scope = Scope::Project
    getter severity_filter : SeverityFilter = SeverityFilter::All

    @pane : CodePane
    @font : Garnet::Text::FontFamily
    @theme : SyntaxTheme
    @workspace_root : String?
    @filter_bar : Entity
    @list : Entity
    @seen_key : UInt64? = nil
    @on_badge_change : Proc(String?, Nil)? = nil

    def initialize(@pane : CodePane, @font : Garnet::Text::FontFamily, *,
                   @workspace_root : String? = nil,
                   @theme : SyntaxTheme = SyntaxTheme.zed_one_dark,
                   @on_badge_change : Proc(String?, Nil)? = nil)
      @entity = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :column, grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32),
        clip: true, rounded_clip: false))
      @entity << U::BoxStyle.new(fill: @theme.sidebar_background)

      @filter_bar = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, padding: 6_f32, gap: 4_f32,
          align: :center, wrap: true, shrink: 0_f32),
        clip: true, rounded_clip: false))
      @filter_bar << U::BoxStyle.new(fill: @theme.sidebar_header, bottom: U::Border.new(1_f32, @theme.sidebar_border))

      @list = U::Widgets.scroll_view(L::Style.new(
        grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32,
        padding: 8_f32, gap: 6_f32))

      @entity << @filter_bar
      @entity << @list
      refresh
    end

    def scope=(value : Scope) : Scope
      return @scope if @scope == value
      @scope = value
      @seen_key = nil
      refresh
      @scope
    end

    def severity_filter=(value : SeverityFilter) : SeverityFilter
      return @severity_filter if @severity_filter == value
      @severity_filter = value
      @seen_key = nil
      refresh
      @severity_filter
    end

    def refresh : Nil
      errors, warnings = @pane.diagnostic_counts
      total = errors + warnings
      @on_badge_change.try &.call(total > 0 ? total.to_s : nil)

      active_path = @pane.active_path.try { |p| File.expand_path(p) }
      key = {
        @pane.diagnostics_revision,
        active_path,
        @scope,
        @severity_filter,
        @pane.linter.running?,
      }.hash
      return if key == @seen_key
      @seen_key = key

      rebuild_filter_bar(errors, warnings)
      rebuild_list(active_path)
    end

    private def rebuild_filter_bar(errors : Int32, warnings : Int32) : Nil
      @filter_bar.children.to_a.each &.kill!

      @filter_bar << filter_chip("All", @severity_filter.all?, "diag-filter:all") do
        self.severity_filter = SeverityFilter::All
      end
      @filter_bar << filter_chip("Errors (#{errors})", @severity_filter.errors?, "diag-filter:errors",
        accent: errors > 0 ? @theme.diagnostic_error : nil) do
        self.severity_filter = SeverityFilter::Errors
      end
      @filter_bar << filter_chip("Warnings (#{warnings})", @severity_filter.warnings?, "diag-filter:warnings",
        accent: warnings > 0 ? @theme.diagnostic_warning : nil) do
        self.severity_filter = SeverityFilter::Warnings
      end

      spacer = U::Widgets.panel(U::Style.new(layout: L::Style.new(grow: 1_f32, basis: L::Length.points(0_f32))))
      @filter_bar << spacer

      scope_label = @scope.project? ? "Project" : "File"
      @filter_bar << filter_chip(scope_label, false, "diag-scope-toggle") do
        self.scope = @scope.project? ? Scope::CurrentFile : Scope::Project
      end

      lint_label = @pane.linter.running? ? "Linting…" : "Lint"
      @filter_bar << filter_chip(lint_label, false, "diag-run-lint") do
        @pane.run_linter
      end
    end

    private def filter_chip(text : String, active : Bool, test_id : String,
                            *, accent : Garnet::Color? = nil, &action : ->) : Entity
      fg = if active
             Garnet::Color::WHITE
           elsif accent
             accent
           else
             @theme.gutter_active_foreground
           end
      btn = U::Widgets.button(U::Label.new(text, @font, 11_f32, fg),
        U::Style.new(layout: L::Style.new(height: L::Length.points(22_f32), padding: 4_f32,
          align: :center, justify: :center, shrink: 0_f32), clip: true, rounded_clip: false))
      btn << U::Semantics.new(:button, text, test_id: test_id)
      btn << U::CursorHint.new(:hand)
      state = btn[U::Interactive].state
      theme = @theme
      base_fill = active ? theme.popup_selected : theme.background
      border_col = active ? theme.caret : theme.gutter_border
      U.bind(btn, U::Bind.apply(-> { {state.hovered?, state.pressed?} }, -> { state.revision }) do |node, (hovered, pressed)|
        fill = pressed ? theme.popup_selected : (hovered ? theme.active_line : base_fill)
        node << U::BoxStyle.new(fill: fill, radius: 4_f32, border: U::Border.new(1_f32, border_col))
      end)
      state.on(:click) do |event|
        event.defer { action.call; nil }
      end
      btn
    end

    private def rebuild_list(active_path : String?) : Nil
      @list.children.to_a.each &.kill!

      if !@pane.editor.diagnostics_enabled?
        @list << empty_message("Diagnostics are turned off. Enable them from the bottom-right Diagnostics menu.")
        return
      end

      grouped = collect_filtered_diagnostics(active_path)
      if grouped.empty?
        msg = if @pane.linter.running?
                "Running linter…"
              elsif @scope.current_file?
                "No errors or warnings in the current file."
              else
                "No errors or warnings."
              end
        @list << empty_message(msg)
        return
      end

      row_index = 0
      grouped.each do |(path, list)|
        @list << file_header(path, list.size)
        list.each do |diag|
          @list << diagnostic_row(path, diag, row_index)
          row_index += 1
        end
      end
    end

    private def collect_filtered_diagnostics(active_path : String?) : Array(Tuple(String, Array(LSP::Diagnostic)))
      source = @pane.all_diagnostics
      entries = [] of Tuple(String, Array(LSP::Diagnostic))
      source.each do |path, list|
        next if @scope.current_file? && active_path && path != active_path
        next if @scope.current_file? && active_path.nil?
        filtered = list.select do |diag|
          case @severity_filter
          in .all?      then true
          in .errors?   then diag.severity.error?
          in .warnings? then diag.severity.warning? || diag.severity.information? || diag.severity.hint?
          end
        end
        entries << {path, filtered} unless filtered.empty?
      end
      entries.sort_by! do |(path, _)|
        {active_path && path == active_path ? 0 : 1, display_path(path)}
      end
      entries
    end

    private def file_header(path : String, count : Int32) : Entity
      row = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, padding: 3_f32, gap: 6_f32, align: :center, shrink: 0_f32),
        clip: true, rounded_clip: false))
      row << U::Widgets.label(U::Label.new(display_path(path), @font, 11.5_f32, @theme.foreground),
        U::Style.new(layout: L::Style.new(grow: 1_f32, min_width: 0_f32, basis: 0_f32), clip: true, rounded_clip: false))
      row << U::Widgets.label(U::Label.new(count.to_s, @font, 10.5_f32, @theme.gutter_foreground),
        U::Style.new(layout: L::Style.new(shrink: 0_f32), clip: true, rounded_clip: false))
      row
    end

    private def diagnostic_row(path : String, diag : LSP::Diagnostic, index : Int32) : Entity
      line = diag.range.start.line + 1
      col = diag.range.start.character + 1
      sev_color = @theme.diagnostic_color(diag.severity)
      sev_tag = case diag.severity
                in .error?       then "ERR"
                in .warning?     then "WARN"
                in .information? then "INFO"
                in .hint?        then "HINT"
                end

      card = U::Widgets.button(style: U::Style.new(
        layout: L::Style.new(direction: :column, padding: 7_f32, gap: 3_f32, shrink: 0_f32),
        clip: true, rounded_clip: false))
      card << U::Semantics.new(:button, "#{sev_tag} #{display_path(path)}:#{line}:#{col} #{diag.message}",
        test_id: "diag-row:#{index}")
      card << U::CursorHint.new(:hand)

      meta = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, gap: 6_f32, align: :center, shrink: 0_f32),
        clip: true, rounded_clip: false))
      meta << U::Widgets.label(U::Label.new(sev_tag, @font, 10.5_f32, sev_color),
        U::Style.new(layout: L::Style.new(shrink: 0_f32), clip: true, rounded_clip: false))
      meta << U::Widgets.label(U::Label.new("Ln #{line}:#{col}", @font, 10.5_f32, @theme.gutter_active_foreground),
        U::Style.new(layout: L::Style.new(shrink: 0_f32), clip: true, rounded_clip: false))
      if src = diag.source
        meta << U::Widgets.label(U::Label.new(src, @font, 10.5_f32, @theme.gutter_foreground),
          U::Style.new(layout: L::Style.new(shrink: 0_f32), clip: true, rounded_clip: false))
      end
      card << meta

      first_line = diag.message.lines.first? || diag.message
      card << U::Widgets.label(U::Label.new(first_line, @font, 11.5_f32, @theme.foreground),
        U::Style.new(layout: L::Style.new(shrink: 0_f32), clip: true, rounded_clip: false))

      state = card[U::Interactive].state
      theme = @theme
      U.bind(card, U::Bind.apply(-> { {state.hovered?, state.pressed?} }, -> { state.revision }) do |node, (hovered, pressed)|
        fill = if pressed
                 theme.sidebar_border
               elsif hovered
                 theme.active_line
               else
                 theme.sidebar_header
               end
        node << U::BoxStyle.new(fill: fill, radius: 5_f32,
          left: U::Border.new(2_f32, sev_color),
          top: U::Border.new(1_f32, theme.sidebar_border),
          right: U::Border.new(1_f32, theme.sidebar_border),
          bottom: U::Border.new(1_f32, theme.sidebar_border))
      end)
      target_path = path
      state.on(:click) do |event|
        event.defer { @pane.reveal_line(target_path, line, col); nil }
      end
      card
    end

    private def empty_message(text : String) : Entity
      box = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(padding: 12_f32, align: :center, justify: :center, shrink: 0_f32),
        clip: true, rounded_clip: false))
      box << U::Widgets.label(U::Label.new(text, @font, 12_f32, @theme.gutter_foreground),
        U::Style.new(layout: L::Style.new(shrink: 0_f32), clip: true, rounded_clip: false))
      box
    end

    private def display_path(path : String) : String
      if root = @workspace_root
        prefix = "#{File.expand_path(root)}#{File::SEPARATOR}"
        return path[prefix.size..] if path.starts_with?(prefix)
      end
      File.basename(path)
    end
  end
end
