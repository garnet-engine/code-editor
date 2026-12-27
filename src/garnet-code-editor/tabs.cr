module Garnet::CodeEditor
  # Multi-file code & asset-preview pane with sub-tabs at the top, a
  # `CodeEditorView` for textual files, and an `ImagePreviewView` for images.
  class CodePane
    alias U = Garnet::UI
    alias L = Garnet::Layout
    alias TabItem = CodeBuffer | ImageTab

    private SIDEBAR_LEFT_CLOSED = Garnet::Vector::Path.build do |path|
      path.move_to(0, 0); path.line_to(14, 0); path.line_to(14, 12); path.line_to(0, 12); path.close
      path.move_to(2, 2); path.line_to(2, 10); path.line_to(4, 10); path.line_to(4, 2); path.close
      path.move_to(6, 2); path.line_to(6, 10); path.line_to(12, 10); path.line_to(12, 2); path.close
    end

    private SIDEBAR_RIGHT_CLOSED = Garnet::Vector::Path.build do |path|
      path.move_to(0, 0); path.line_to(14, 0); path.line_to(14, 12); path.line_to(0, 12); path.close
      path.move_to(2, 2); path.line_to(2, 10); path.line_to(8, 10); path.line_to(8, 2); path.close
      path.move_to(10, 2); path.line_to(10, 10); path.line_to(12, 10); path.line_to(12, 2); path.close
    end

    private CARET_DOWN_ICON = Garnet::Vector::Path.build do |path|
      path.move_to(0, 1); path.line_to(7, 1); path.line_to(3.5_f32, 5.5_f32); path.close
    end

    private CHECK_ICON = Garnet::Vector::Path.build do |path|
      path.move_to(1.2_f32, 5.2_f32)
      path.line_to(4.2_f32, 8.2_f32)
      path.line_to(9.8_f32, 2.2_f32)
      path.line_to(8.6_f32, 1.0_f32)
      path.line_to(4.2_f32, 5.8_f32)
      path.line_to(2.4_f32, 4.0_f32)
      path.close
    end

    getter entity : Entity
    getter editor : CodeEditorView
    getter image_preview : ImagePreviewView
    getter tabs = [] of TabItem
    getter active_index : Int32? = nil
    # Breakpoints toggled in the gutter, per file; a debug session sends them.
    getter breakpoints = BreakpointStore.new

    property image_loader : Proc(String, Garnet::Graphics::Texture?)? = nil
    property on_active_change : Proc(String?, Nil)?
    property on_save : Proc(CodeBuffer, Nil)?
    property on_shard_added : Proc(String, Nil)?
    getter right_sidebar : Entity? = nil
    property on_side_panel_toggle : Proc(Bool, Nil)? = nil

    @tab_bar : Entity
    @tabs_strip : Entity
    @right_sidebar_expand_btn : Entity? = nil
    @ui_font : Garnet::Text::FontFamily
    @theme : SyntaxTheme
    @registry : TreeSitter::LanguageRegistry
    @sidebar : Entity?
    @overlay_root : Entity? = nil
    @confirm_dialog : Entity? = nil
    @confirm_body : Entity? = nil
    @diag_popover : Entity? = nil
    @diag_popover_body : Entity? = nil
    @diag_anchor : Entity? = nil
    @status_controls_key : UInt64? = nil
    @pending_close_index : Int32? = nil
    @pending_quit_callback : Proc(Nil)? = nil

    def initialize(code_font : Garnet::Text::FontFamily, @ui_font : Garnet::Text::FontFamily = code_font,
                   workspace_root : String? = nil,
                   @theme : SyntaxTheme = SyntaxTheme.zed_one_dark,
                   @registry : TreeSitter::LanguageRegistry = TreeSitter::LanguageRegistry.default,
                   @image_loader : Proc(String, Garnet::Graphics::Texture?)? = nil,
                   @sidebar : Entity? = nil)
      @entity = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :column, grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32),
        clip: true, rounded_clip: false))

      @tab_bar = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, height: L::Length.points(36_f32),
          padding: 3_f32, gap: 4_f32, align: :center, shrink: 0_f32),
        clip: true, rounded_clip: false))
      @tab_bar << U::BoxStyle.new(fill: @theme.gutter_background, bottom: U::Border.new(1_f32, @theme.gutter_border))

      if sidebar = @sidebar
        expand_btn = U::Widgets.button(style: U::Style.new(
          layout: L::Style.new(width: L::Length.points(26_f32), height: L::Length.points(26_f32),
            padding: 6_f32, shrink: 0_f32, display: !sidebar[U::Collapsed]?.nil?),
          clip: true, rounded_clip: false))
        expand_btn << U::Icon.new(SIDEBAR_LEFT_CLOSED, @theme.gutter_active_foreground)
        expand_btn << U::Semantics.new(:button, "Expand Files", test_id: "toggle:files")
        expand_btn << U::CursorHint.new(:hand)
        estate = expand_btn[U::Interactive].state
        theme = @theme
        # Shown only while the sidebar is collapsed.
        expand_btn << U::Bind.apply(-> { !sidebar.dead? && !sidebar[U::Collapsed]?.nil? }) do |node, closed|
          node << node[U::Style].with_display(closed)
        end
        U.bind(expand_btn, U::Bind.apply(-> { {estate.hovered?, estate.pressed?} }, -> { estate.revision }) do |node, (hovered, pressed)|
          fill = pressed ? theme.popup_selected : (hovered ? theme.active_line : nil)
          node << U::BoxStyle.new(fill: fill, radius: 4_f32)
        end)
        estate.on(:click) do |event|
          event.defer { sidebar.delete(U::Collapsed) unless sidebar.dead?; nil }
        end
        @tab_bar << expand_btn
      end

      @tabs_strip = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, grow: 1_f32, min_width: 0_f32, basis: 0_f32,
          gap: 3_f32, align: :center),
        clip: true, rounded_clip: false))
      @tab_bar << @tabs_strip

      # Right-sidebar expand toggle aligned along the top tab bar (matching Scenes/Assets sidebars).
      right_expand = U::Widgets.button(style: U::Style.new(
        layout: L::Style.new(width: L::Length.points(26_f32), height: L::Length.points(26_f32),
          padding: 6_f32, shrink: 0_f32, display: false),
        clip: true, rounded_clip: false))
      right_expand << U::Icon.new(SIDEBAR_RIGHT_CLOSED, @theme.gutter_active_foreground)
      right_expand << U::Semantics.new(:button, "Expand Diagnostics", test_id: "toggle:diagnostics")
      right_expand << U::CursorHint.new(:hand)
      rstate = right_expand[U::Interactive].state
      rtheme = @theme
      right_expand << U::Bind.apply(-> {
        rsidebar = @right_sidebar
        !rsidebar.nil? && !rsidebar.dead? && !rsidebar[U::Collapsed]?.nil?
      }) do |node, closed|
        node << node[U::Style].with_display(closed)
      end
      U.bind(right_expand, U::Bind.apply(-> { {rstate.hovered?, rstate.pressed?} }, -> { rstate.revision }) do |node, (hovered, pressed)|
        fill = pressed ? rtheme.popup_selected : (hovered ? rtheme.active_line : nil)
        node << U::BoxStyle.new(fill: fill, radius: 4_f32)
      end)
      rstate.on(:click) do |event|
        event.defer { set_side_panel_open(true); nil }
      end
      @right_sidebar_expand_btn = right_expand
      @tab_bar << right_expand

      autocomplete = AutocompleteEngine.new(workspace_root)
      @code_font = code_font
      @editor = CodeEditorView.new(code_font, @ui_font, theme: @theme, autocomplete: autocomplete)
      @image_preview = ImagePreviewView.new(@ui_font, theme: @theme)
      @image_preview.entity << @image_preview.entity[U::Style].with_display(false)

      @editor.breakpoints = @breakpoints
      @editor.on_save = ->(buf : CodeBuffer) do
        record_save(buf)
        rebuild_tabs
        @on_save.try &.call(buf)
        nil
      end
      @editor.on_buffer_change = ->(_buf : CodeBuffer) do
        rebuild_tabs
        nil
      end
      @editor.on_shard_added = ->(shard_name : String) do
        reload_shard_yml_tab
        @on_shard_added.try &.call(shard_name)
        nil
      end
      @editor.on_view_options_change = -> do
        @status_controls_key = nil
        sync_status_controls
        rebuild_diagnostics_popover if diagnostics_popover_open?
        nil
      end

      @entity << @tab_bar
      @entity << @editor.entity
      @entity << @image_preview.entity
      rebuild_tabs
      sync_status_controls
    end

    # Render a read-only code sample with this pane's language registry and
    # colors, without opening a tab or touching the active document.
    def snippet(source : String, language : String? = nil, *, size = 13_f32) : U::RichLabel
      buffer = CodeBuffer.new(source, registry: @registry, language_id: language)
      text = buffer.text
      spans = [] of Garnet::Text::RichSpan
      offset = 0
      buffer.highlights_for_lines(0, buffer.line_count - 1).each do |token|
        if offset < token.start_byte
          spans << snippet_span(text, offset, token.start_byte, @theme.foreground)
        end
        spans << snippet_span(text, token.start_byte, token.end_byte, @theme.color_for(token.capture))
        offset = token.end_byte
      end
      spans << snippet_span(text, offset, text.bytesize, @theme.foreground) if offset < text.bytesize
      U::RichLabel.new(spans, @code_font, size, @theme.foreground)
    end

    private def snippet_span(text, first, last, color) : Garnet::Text::RichSpan
      part = text.byte_slice(first, last - first)
      Garnet::Text::RichSpan.new(part.gsub('\t', "  "), Garnet::Text::SpanStyle.new(color: color))
    end

    def workspace_root=(root : String?) : Nil
      @editor.autocomplete.workspace_root = root
      linter.workspace_root = root
    end

    def right_sidebar=(sidebar : Entity?) : Entity?
      @right_sidebar = sidebar
      sync_right_sidebar_button
      @right_sidebar
    end

    def side_panel_open? : Bool
      sidebar = @right_sidebar
      return false if !sidebar || sidebar.dead?
      sidebar[U::Collapsed]?.nil?
    end

    # A saved layout can be restored without firing the user toggle callback.
    def set_side_panel_open(open : Bool, *, notify : Bool = true) : Nil
      if sidebar = @right_sidebar
        unless sidebar.dead?
          if open
            sidebar.delete(U::Collapsed)
          else
            sidebar << U::Collapsed.new
          end
        end
      end
      sync_right_sidebar_button
      @on_side_panel_toggle.try(&.call(open)) if notify
      @status_controls_key = nil
      sync_status_controls
    end

    private def sync_right_sidebar_button : Nil
      if btn = @right_sidebar_expand_btn
        unless btn.dead?
          sidebar = @right_sidebar
          closed = !sidebar.nil? && !sidebar.dead? && !sidebar[U::Collapsed]?.nil?
          btn << btn[U::Style].with_display(closed)
        end
      end
    end

    def toggle_side_panel : Bool
      next_open = !side_panel_open?
      set_side_panel_open(next_open)
      next_open
    end

    # Updates open tabs whose file (or parent folder) was renamed on disk.
    def update_renamed_path(old_path : String, new_path : String) : Nil
      old_norm = File.expand_path(old_path)
      new_norm = File.expand_path(new_path)
      prefix = File.join(old_norm, "")
      changed = false
      @tabs.each_with_index do |item, idx|
        item_path = item.path.try { |p| File.expand_path(p) } || next
        updated = if item_path == old_norm
                    new_norm
                  elsif item_path.starts_with?(prefix)
                    new_norm + item_path[old_norm.size..]
                  end
        next unless updated
        if item.is_a?(CodeBuffer)
          item.rebind_path(updated, @registry)
        else
          @tabs[idx] = ImageTab.new(updated, item.texture, item.file_size)
        end
        changed = true
      end
      return unless changed
      rebuild_tabs
      if idx = @active_index
        select_tab(idx)
      end
    end

    # Closes any open tabs matching *deleted_path* (or inside it if a folder).
    def close_paths_under(deleted_path : String) : Nil
      norm = File.expand_path(deleted_path)
      prefix = File.join(norm, "")
      idx = @tabs.size - 1
      while idx >= 0
        item_path = @tabs[idx].path.try { |p| File.expand_path(p) }
        if item_path && (item_path == norm || item_path.starts_with?(prefix))
          close_tab(idx)
        end
        idx -= 1
      end
    end

    private def reload_shard_yml_tab : Nil
      root = @editor.autocomplete.workspace_root || return
      target = File.expand_path(File.join(root, "shard.yml"))
      return unless File.file?(target)
      @tabs.each_with_index do |item, idx|
        next if !item.is_a?(CodeBuffer) || item.dirty?
        next unless item.path.try { |path| File.expand_path(path) == target }
        reloaded = CodeBuffer.open(target, @registry)
        @tabs[idx] = reloaded
        @editor.buffer = reloaded if @active_index == idx
        rebuild_tabs
        break
      end
    end

    # Mounts modal confirmation dialogs on the top-level UI stage so their
    # backdrop covers the full window.
    def attach_overlay_root(root : Entity) : Nil
      @overlay_root = root
    end

    def dirty_buffers : Array(CodeBuffer)
      buffers.select(&.dirty?)
    end

    def dirty? : Bool
      @tabs.any? { |t| t.is_a?(CodeBuffer) && t.dirty? }
    end

    def confirm_open? : Bool
      @confirm_dialog.try { |dialog| !dialog.dead? && dialog[U::Shown].shown? } || false
    end

    # Requests closing tab *index*, prompting to save if it has unsaved edits.
    def request_close_tab(index : Int32) : Nil
      return unless 0 <= index < @tabs.size
      tab = @tabs[index]
      if tab.is_a?(CodeBuffer) && tab.dirty?
        @pending_close_index = index
        @pending_quit_callback = nil
        show_confirm_dialog(
          "Save changes to #{tab.display_name}?",
          "Your changes will be discarded if you close without saving.",
          save_label: "Save & Close",
          discard_label: "Discard"
        )
      else
        close_tab(index)
      end
    end

    # Checks for any unsaved code tabs before closing the workspace/window.
    # Invokes *on_proceed* immediately when clean, or after Save/Discard.
    def request_close_all(&on_proceed : -> Nil) : Bool
      dirty = dirty_buffers
      if dirty.empty?
        on_proceed.call
        return true
      end
      @pending_close_index = nil
      @pending_quit_callback = on_proceed
      title = if dirty.size == 1
                "Save changes to #{dirty.first.display_name}?"
              else
                "Save changes to #{dirty.size} unsaved files?"
              end
      show_confirm_dialog(
        title,
        "Unsaved code changes will be discarded if you close without saving.",
        save_label: "Save & Quit",
        discard_label: "Discard & Quit"
      )
      false
    end

    def dismiss_confirm : Nil
      @pending_close_index = nil
      @pending_quit_callback = nil
      @confirm_dialog.try { |dialog| dialog << U::Shown.new(false) unless dialog.dead? }
    end

    def buffers : Array(CodeBuffer)
      @tabs.compact_map { |t| t.as?(CodeBuffer) }
    end

    # Commit a replacement prepared by an external tool against an open
    # draft. Ignore stale results, including a reopened tab for the same path.
    # The edit is one undo step, independent of typing or the active tab.
    def replace_contents(buffer : CodeBuffer, revision : UInt64, content : String) : Bool
      return false unless buffer.revision == revision && @tabs.any? { |tab| tab.as?(CodeBuffer).same?(buffer) }
      buffer.replace_contents(content)
      return true if buffer.revision == revision
      if active_buffer.same?(buffer)
        @editor.dismiss_completion
        @editor.clear_hover
        sync_status
      end
      rebuild_tabs
      true
    end

    def active_tab : TabItem?
      @active_index.try { |i| @tabs[i]? }
    end

    def active_buffer : CodeBuffer?
      active_tab.as?(CodeBuffer)
    end

    def active_image : ImageTab?
      active_tab.as?(ImageTab)
    end

    def active_path : String?
      active_tab.try(&.path)
    end

    def open_paths : Array(String)
      @tabs.compact_map(&.path)
    end

    def sync_status : Nil
      if active_tab.is_a?(ImageTab)
        @image_preview.sync_status
      else
        @editor.sync_status
        sync_status_controls
      end
    end

    def diagnostics_popover_open? : Bool
      @diag_popover.try { |p| !p.dead? && p[U::Shown]?.try(&.shown?) } || false
    end

    def close_diagnostics_popover : Nil
      @diag_popover.try { |p| p << U::Shown.new(false) unless p.dead? }
    end

    # Refreshes the right-side controls on the editor's bottom status bar when
    # wrap state, diagnostic toggles, counts, or right-sidebar state change.
    def sync_status_controls : Nil
      errors, warnings = diagnostic_counts
      open = side_panel_open?
      key = {
        @editor.word_wrap?,
        @editor.diagnostics_enabled?,
        @editor.show_diagnostic_squiggles?,
        @editor.show_diagnostic_markers?,
        @editor.show_hover_diagnostics?,
        linter.enabled?,
        errors,
        warnings,
        open,
      }.hash
      return if key == @status_controls_key
      @status_controls_key = key

      was_popover_open = diagnostics_popover_open?
      if old = @diag_popover
        old.kill! unless old.dead?
        @diag_popover = nil
        @diag_popover_body = nil
      end

      tray = @editor.status_right
      # A detached builder keeps dead children until its next update. Remove
      # old controls now so the tree can be adopted immediately after restore.
      tray.children.to_a.each do |control|
        tray.world ? control.kill! : tray.delete(control)
      end

      # 1. Word Wrap toggle
      wrap_on = @editor.word_wrap?
      wrap_btn = status_chip(wrap_on ? "Wrap: On" : "Wrap", active: wrap_on,
        tooltip: "Toggle word wrap", test_id: "code-status-wrap") do
        @editor.toggle_word_wrap
      end
      tray << wrap_btn

      # 2. Diagnostics info & options popover button
      diag_on = @editor.diagnostics_enabled?
      diag_label = if !diag_on
                     "Diagnostics: Off"
                   elsif !@editor.show_diagnostic_squiggles?
                     "Diagnostics (No Squiggles)"
                   else
                     "Diagnostics"
                   end
      diag_btn = status_chip(diag_label, active: diag_on && @editor.show_diagnostic_squiggles?,
        tooltip: "Diagnostic and linting options", test_id: "code-status-diagnostics", dropdown: true) do
        toggle_diagnostics_popover
      end
      @diag_anchor = diag_btn
      tray << diag_btn

      # 3. Right sidebar toggle with live Error / Warning counters
      tray << build_panel_toggle_chip(errors, warnings, open)

      if was_popover_open
        open_diagnostics_popover
      end
    end

    private def status_chip(text : String, *, active : Bool, tooltip : String, test_id : String,
                            dropdown : Bool = false, &action : ->) : Entity
      fg = active ? @theme.caret : @theme.gutter_active_foreground
      btn = U::Widgets.button(style: U::Style.new(
        layout: L::Style.new(direction: :row, height: L::Length.points(18_f32), padding: 3_f32,
          gap: 4_f32, align: :center, justify: :center, shrink: 0_f32),
        clip: true, rounded_clip: false))
      btn << U::Widgets.label(U::Label.new(text, @ui_font, 11_f32, fg),
        U::Style.new(layout: L::Style.new(shrink: 0_f32), clip: true, rounded_clip: false))
      if dropdown
        arrow = U::Widgets.panel(U::Style.new(layout: L::Style.new(
          width: L::Length.points(7_f32), height: L::Length.points(6_f32), shrink: 0_f32)))
        arrow << U::Icon.new(CARET_DOWN_ICON, fg)
        btn << arrow
      end
      btn << U::Semantics.new(:button, tooltip, test_id: test_id)
      btn << U::CursorHint.new(:hand)
      state = btn[U::Interactive].state
      theme = @theme
      base_fill = active ? Garnet::Color.new(theme.caret.red, theme.caret.green, theme.caret.blue, 0.14_f32) : nil
      border_col = active ? Garnet::Color.new(theme.caret.red, theme.caret.green, theme.caret.blue, 0.40_f32) : nil
      U.bind(btn, U::Bind.apply(-> { {state.hovered?, state.pressed?} }, -> { state.revision }) do |node, (hovered, pressed)|
        fill = if pressed
                 theme.popup_selected
               elsif hovered
                 theme.active_line
               else
                 base_fill
               end
        border = border_col ? U::Border.new(1_f32, border_col) : nil
        node << U::BoxStyle.new(fill: fill, radius: 4_f32, border: border)
      end)
      state.on(:click) do |event|
        event.defer { action.call; nil }
      end
      btn
    end

    private def build_panel_toggle_chip(errors : Int32, warnings : Int32, open : Bool) : Entity
      btn = U::Widgets.button(style: U::Style.new(
        layout: L::Style.new(direction: :row, height: L::Length.points(18_f32), padding: 3_f32,
          gap: 5_f32, align: :center, justify: :center, shrink: 0_f32),
        clip: true, rounded_clip: false))
      btn << U::Semantics.new(:button, "Toggle Diagnostics Sidebar (#{errors} errors, #{warnings} warnings)",
        test_id: "code-status-panel")
      btn << U::CursorHint.new(:hand)

      err_color = errors > 0 ? @theme.diagnostic_error : @theme.gutter_foreground
      warn_color = warnings > 0 ? @theme.diagnostic_warning : @theme.gutter_foreground
      err_lbl = U::Widgets.label(U::Label.new("#{errors}E", @ui_font, 11_f32, err_color),
        U::Style.new(layout: L::Style.new(shrink: 0_f32), clip: true, rounded_clip: false))
      warn_lbl = U::Widgets.label(U::Label.new("#{warnings}W", @ui_font, 11_f32, warn_color),
        U::Style.new(layout: L::Style.new(shrink: 0_f32), clip: true, rounded_clip: false))
      btn << err_lbl
      btn << warn_lbl

      state = btn[U::Interactive].state
      theme = @theme
      base_fill = open ? Garnet::Color.new(theme.caret.red, theme.caret.green, theme.caret.blue, 0.14_f32) : nil
      border_col = open ? Garnet::Color.new(theme.caret.red, theme.caret.green, theme.caret.blue, 0.40_f32) : nil
      U.bind(btn, U::Bind.apply(-> { {state.hovered?, state.pressed?} }, -> { state.revision }) do |node, (hovered, pressed)|
        fill = if pressed
                 theme.popup_selected
               elsif hovered
                 theme.active_line
               else
                 base_fill
               end
        border = border_col ? U::Border.new(1_f32, border_col) : nil
        node << U::BoxStyle.new(fill: fill, radius: 4_f32, border: border)
      end)
      state.on(:click) do |event|
        event.defer { toggle_side_panel; nil }
      end
      btn
    end

    private def toggle_diagnostics_popover : Nil
      if diagnostics_popover_open?
        close_diagnostics_popover
      else
        open_diagnostics_popover
      end
    end

    private def open_diagnostics_popover : Nil
      anchor = @diag_anchor
      return if !anchor || anchor.dead?
      host = @overlay_root || @entity
      if (existing = @diag_popover) && !existing.dead?
        rebuild_diagnostics_popover
        existing << U::Shown.new(true)
        return
      end
      popup = U::Widgets.popover(host, anchor, 224_f32, 186_f32,
        modal: true, gap: 6_f32, side: U::AnchorSide::Top, align: U::AnchorAlign::End)
      popup << U::BoxStyle.new(fill: @theme.popup_background, radius: 6_f32,
        border: U::Border.new(1_f32, @theme.popup_border))
      body = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :column, grow: 1_f32, padding: 6_f32, gap: 3_f32),
        clip: true, rounded_clip: false))
      popup << body
      @diag_popover = popup
      @diag_popover_body = body
      rebuild_diagnostics_popover
      popup << U::Shown.new(true)
    end

    private def rebuild_diagnostics_popover : Nil
      body = @diag_popover_body
      return if !body || body.dead?
      body.children.to_a.each &.kill!

      body << popover_toggle_row("Diagnostics", @editor.diagnostics_enabled?, "code-diag-opt:enabled") do
        @editor.diagnostics_enabled = !@editor.diagnostics_enabled?
      end
      body << popover_toggle_row("Inline Squiggles", @editor.show_diagnostic_squiggles?, "code-diag-opt:squiggles",
        enabled: @editor.diagnostics_enabled?) do
        @editor.show_diagnostic_squiggles = !@editor.show_diagnostic_squiggles?
      end
      body << popover_toggle_row("Gutter Markers", @editor.show_diagnostic_markers?, "code-diag-opt:markers",
        enabled: @editor.diagnostics_enabled?) do
        @editor.show_diagnostic_markers = !@editor.show_diagnostic_markers?
      end
      body << popover_toggle_row("Hover Diagnostics", @editor.show_hover_diagnostics?, "code-diag-opt:hover",
        enabled: @editor.diagnostics_enabled?) do
        @editor.show_hover_diagnostics = !@editor.show_hover_diagnostics?
      end
      lint_label = linter.ameba_available? ? "Code Linting (Ameba)" : "Code Linting (JSON)"
      body << popover_toggle_row(lint_label, linter.enabled?, "code-diag-opt:lint") do
        linter.enabled = !linter.enabled?
        @status_controls_key = nil
        sync_status_controls
        rebuild_diagnostics_popover
      end

      sep = U::Widgets.panel(U::Style.new(layout: L::Style.new(height: L::Length.points(1_f32), shrink: 0_f32)))
      sep << U::BoxStyle.new(fill: @theme.gutter_border)
      body << sep

      body << popover_action_row("Run Lint Now", "code-diag-opt:run") do
        close_diagnostics_popover
        run_linter
      end
    end

    private def popover_toggle_row(label : String, checked : Bool, test_id : String, *, enabled : Bool = true, &action : ->) : Entity
      fg = if !enabled
             @theme.gutter_foreground
           elsif checked
             @theme.foreground
           else
             @theme.gutter_active_foreground
           end
      btn = U::Widgets.button(style: U::Style.new(
        layout: L::Style.new(direction: :row, height: L::Length.points(24_f32), padding: 4_f32,
          gap: 6_f32, align: :center, justify: :start, shrink: 0_f32),
        clip: true, enabled: enabled, rounded_clip: false))
      check_box = U::Widgets.panel(U::Style.new(layout: L::Style.new(
        width: L::Length.points(11_f32), height: L::Length.points(10_f32), shrink: 0_f32)))
      check_box << U::Icon.new(CHECK_ICON, enabled ? @theme.caret : @theme.gutter_foreground) if checked
      btn << check_box
      btn << U::Widgets.label(U::Label.new(label, @ui_font, 12_f32, fg),
        U::Style.new(layout: L::Style.new(grow: 1_f32, min_width: 0_f32, basis: 0_f32), clip: true, rounded_clip: false))
      btn << U::Semantics.new(:menu_item, label, test_id: test_id)
      btn << U::CursorHint.new(:hand)
      state = btn[U::Interactive].state
      theme = @theme
      U.bind(btn, U::Bind.apply(-> { {state.hovered?, state.pressed?} }, -> { state.revision }) do |node, (hovered, pressed)|
        fill = pressed ? theme.popup_selected : (hovered && enabled ? theme.active_line : nil)
        node << U::BoxStyle.new(fill: fill, radius: 4_f32)
      end)
      state.on(:click) do |event|
        event.defer { action.call; nil } if enabled
      end
      btn
    end

    private def popover_action_row(label : String, test_id : String, &action : ->) : Entity
      btn = U::Widgets.button(style: U::Style.new(
        layout: L::Style.new(direction: :row, height: L::Length.points(24_f32), padding: 4_f32,
          gap: 6_f32, align: :center, justify: :start, shrink: 0_f32),
        clip: true, rounded_clip: false))
      spacer = U::Widgets.panel(U::Style.new(layout: L::Style.new(
        width: L::Length.points(11_f32), height: L::Length.points(10_f32), shrink: 0_f32)))
      btn << spacer
      btn << U::Widgets.label(U::Label.new(label, @ui_font, 12_f32, @theme.caret),
        U::Style.new(layout: L::Style.new(grow: 1_f32, min_width: 0_f32, basis: 0_f32), clip: true, rounded_clip: false))
      btn << U::Semantics.new(:menu_item, label, test_id: test_id)
      btn << U::CursorHint.new(:hand)
      state = btn[U::Interactive].state
      theme = @theme
      U.bind(btn, U::Bind.apply(-> { {state.hovered?, state.pressed?} }, -> { state.revision }) do |node, (hovered, pressed)|
        fill = pressed ? theme.popup_selected : (hovered ? theme.active_line : nil)
        node << U::BoxStyle.new(fill: fill, radius: 4_f32)
      end)
      state.on(:click) do |event|
        event.defer { action.call; nil }
      end
      btn
    end

    # Opens a textual file in the code editor or an image file in the image
    # previewer. Returns `nil` for non-textual binary files (or images when no
    # `image_loader` is configured).
    def open_file(path : String) : TabItem?
      normalized = File.expand_path(path)
      if idx = @tabs.index { |t| t.path.try { |p| File.expand_path(p) == normalized } }
        select_tab(idx)
        return @tabs[idx]
      end

      case FileKind.classify(normalized)
      when .binary?
        nil
      when .image?
        loader = @image_loader
        return nil unless loader && File.file?(normalized)
        tex = loader.call(normalized)
        return nil unless tex
        size = File.size(normalized) rescue 0_i64
        open_tab(ImageTab.new(normalized, tex, size))
      when .text?
        buf = CodeBuffer.open(normalized, registry: @registry)
        open_buffer(buf)
      end
    end

    def open_buffer(buffer : CodeBuffer) : CodeBuffer
      open_tab(buffer)
      buffer
    end

    def open_tab(tab : TabItem) : TabItem
      @tabs << tab
      select_tab(@tabs.size - 1)
      tab
    end

    def select_tab(index : Int32) : Nil
      return unless 0 <= index < @tabs.size
      @active_index = index
      apply_active_tab
      rebuild_tabs
      @on_active_change.try &.call(active_path)
    end

    def close_tab(index : Int32) : Nil
      return unless 0 <= index < @tabs.size
      @tabs.delete_at(index)
      if @tabs.empty?
        @active_index = nil
      else
        cur = @active_index || 0
        @active_index = if index < cur
                          cur - 1
                        elsif index == cur
                          {index, @tabs.size - 1}.min
                        else
                          cur
                        end
      end
      apply_active_tab
      rebuild_tabs
      @on_active_change.try &.call(active_path)
    end

    def save_active : Bool
      buf = active_buffer
      return false unless buf
      if buf.save
        record_save(buf)
        rebuild_tabs
        @on_save.try &.call(buf)
        true
      else
        false
      end
    end

    def save_all : Int32
      saved = 0
      @tabs.each do |tab|
        if tab.is_a?(CodeBuffer) && tab.dirty? && tab.save
          saved += 1
          record_save(tab)
          @on_save.try &.call(tab)
        end
      end
      rebuild_tabs if saved > 0
      saved
    end

    private def apply_active_tab : Nil
      case current = active_tab
      when ImageTab
        @editor.buffer = nil
        @image_preview.image = current
        @editor.entity << @editor.entity[U::Style].with_display(false)
        @image_preview.entity << @image_preview.entity[U::Style].with_display(true)
      when CodeBuffer
        @image_preview.image = nil
        @editor.buffer = current
        @image_preview.entity << @image_preview.entity[U::Style].with_display(false)
        @editor.entity << @editor.entity[U::Style].with_display(true)
      else
        @image_preview.image = nil
        @editor.buffer = nil
        @image_preview.entity << @image_preview.entity[U::Style].with_display(false)
        @editor.entity << @editor.entity[U::Style].with_display(true)
      end
    end

    private def rebuild_tabs : Nil
      @tabs_strip.children.to_a.each &.kill!
      if @tabs.empty?
        hint = U::Widgets.label(U::Label.new("No open files", @ui_font, 12_f32, @theme.gutter_foreground),
          U::Style.new(layout: L::Style.new(padding: 4_f32), clip: true, rounded_clip: false))
        @tabs_strip << hint
        return
      end

      @tabs.each_with_index do |item, idx|
        active = idx == @active_index
        tab_bg = active ? @theme.background : @theme.gutter_background
        tab_fg = active ? Garnet::Color::WHITE : @theme.gutter_active_foreground

        tab = U::Widgets.panel(U::Style.new(
          layout: L::Style.new(direction: :row, height: L::Length.points(28_f32),
            padding: 4_f32, gap: 6_f32, align: :center, shrink: 0_f32),
          clip: true, rounded_clip: false))
        tab << U::BoxStyle.new(
          fill: tab_bg,
          corners: active ? {3_f32, 3_f32, 0_f32, 0_f32} : {3_f32, 3_f32, 3_f32, 3_f32},
          bottom: active ? U::Border.new(2_f32, @theme.caret) : nil,
          border: active ? nil : U::Border.new(1_f32, @theme.gutter_border)
        )

        dirty = item.is_a?(CodeBuffer) && item.dirty?
        # Blue unsaved-changes dot shown ONLY when the tab has unsaved edits
        if dirty
          dot = U::Widgets.panel(U::Style.new(
            layout: L::Style.new(width: L::Length.points(7_f32), height: L::Length.points(7_f32), shrink: 0_f32),
            clip: false, rounded_clip: false))
          dot << U::BoxStyle.new(fill: @theme.caret, radius: 3.5_f32)
          dot << U::Semantics.new(:status, "Unsaved changes", test_id: "code-tab-dirty:#{idx}")
          tab << dot
        end

        title = item.display_name
        tab << build_tab_icon(item)

        select_btn = U::Widgets.button(U::Label.new(title, @ui_font, 12_f32, tab_fg),
          U::Style.new(layout: L::Style.new(padding: 2_f32, shrink: 0_f32), clip: true, rounded_clip: false))
        select_btn << U::CursorHint.new(:hand)
        select_btn << U::Semantics.new(:tab, title, test_id: "code-tab:#{idx}")
        select_btn[U::Interactive].state.on(:click) do |event|
          event.defer { select_tab(idx); nil }
        end
        tab << select_btn

        close_btn = U::Widgets.button(U::Label.new("×", @ui_font, 13_f32, @theme.gutter_foreground),
          U::Style.new(layout: L::Style.new(width: L::Length.points(18_f32), height: L::Length.points(18_f32),
            align: :center, justify: :center, shrink: 0_f32), clip: true, rounded_clip: false))
        close_btn << U::CursorHint.new(:hand)
        close_btn << U::Semantics.new(:button, "Close #{item.display_name}", test_id: "code-tab-close:#{idx}")
        close_btn[U::Interactive].state.on(:click) do |event|
          event.defer { request_close_tab(idx); nil }
        end
        tab << close_btn

        @tabs_strip << tab
      end
    end

    private def build_tab_icon(item : TabItem) : Entity
      icon_spec = FileIcons.for_path(item.path || item.display_name)
      tab_icon = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(width: L::Length.points(12_f32), height: L::Length.points(12_f32), shrink: 0_f32),
        clip: false, rounded_clip: false))
      tab_icon << U::Icon.new(icon_spec.path, icon_spec.color)
      tab_icon
    end

    private def ensure_confirm_dialog : Entity
      if (existing = @confirm_body) && !existing.dead? && (dlg = @confirm_dialog) && !dlg.dead?
        return existing
      end
      host = @overlay_root || @entity
      dialog = U::Widgets.dialog(host, 420_f32, 156_f32,
        label: "Unsaved changes", alert: true, dismiss_outside: true,
        backdrop: Garnet::Color.new(0_f32, 0_f32, 0_f32, 0.50_f32))
      dialog << U::BoxStyle.new(fill: @theme.popup_background, radius: 8_f32,
        border: U::Border.new(1_f32, @theme.popup_border))
      body = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :column, grow: 1_f32, padding: 16_f32, gap: 10_f32),
        clip: true, rounded_clip: false))
      dialog << body
      @confirm_dialog = dialog
      @confirm_body = body
      body
    end

    private def show_confirm_dialog(title : String, message : String, *, save_label : String, discard_label : String) : Nil
      body = ensure_confirm_dialog
      body.children.to_a.each &.kill!

      body << U::Widgets.label(U::Label.new(title, @ui_font, 15_f32, Garnet::Color::WHITE),
        U::Style.new(layout: L::Style.new(shrink: 0_f32), clip: true, rounded_clip: false))
      body << U::Widgets.label(U::Label.new(message, @ui_font, 12.5_f32, @theme.gutter_active_foreground),
        U::Style.new(layout: L::Style.new(grow: 1_f32, min_height: 0_f32), clip: true, rounded_clip: false))

      actions = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, gap: 8_f32, align: :center, justify: :end, shrink: 0_f32),
        clip: false, rounded_clip: false))

      cancel_btn = dialog_button("Cancel", @theme.active_line, @theme.foreground, "unsaved-cancel") do
        dismiss_confirm
      end
      discard_btn = dialog_button(discard_label, SyntaxTheme.hex(0x5A252C_u32), SyntaxTheme.hex(0xF5B5BC_u32), "unsaved-discard") do
        idx = @pending_close_index
        quit = @pending_quit_callback
        dismiss_confirm
        if idx
          close_tab(idx)
        elsif quit
          quit.call
        end
      end
      save_btn = dialog_button(save_label, @theme.caret, SyntaxTheme.hex(0x0E141F_u32), "unsaved-save") do
        idx = @pending_close_index
        quit = @pending_quit_callback
        dismiss_confirm
        if idx
          if (tab = @tabs[idx]?) && tab.is_a?(CodeBuffer)
            if tab.save
              record_save(tab)
              @on_save.try &.call(tab)
            end
          end
          close_tab(idx)
        elsif quit
          save_all
          quit.call
        end
      end

      actions << cancel_btn
      actions << discard_btn
      actions << save_btn
      body << actions
      @confirm_dialog.try { |dialog| dialog << U::Shown.new(true) }
    end

    private def dialog_button(text : String, fill : Garnet::Color, fg : Garnet::Color, test_id : String, &action : -> Nil) : Entity
      btn = U::Widgets.button(U::Label.new(text, @ui_font, 12.5_f32, fg),
        U::Style.new(layout: L::Style.new(height: L::Length.points(30_f32), padding: 7_f32,
          align: :center, justify: :center, shrink: 0_f32), clip: true, rounded_clip: false))
      btn << U::BoxStyle.new(fill: fill, radius: 5_f32, border: U::Border.new(1_f32, @theme.popup_border))
      btn << U::CursorHint.new(:hand)
      btn << U::Semantics.new(:button, text, test_id: test_id)
      btn[U::Interactive].state.on(:click) do |event|
        event.defer { action.call; nil }
      end
      btn
    end

    private def file_accent_color(name : String) : Garnet::Color
      base = name.downcase
      return @theme.color_for("string") if base == "build" || base.starts_with?("build-")
      case File.extname(base)
      when ".cr", ".ecr" then @theme.color_for("function")
      when ".slang", ".glsl", ".vert", ".frag", ".comp", ".geom", ".tesc", ".tese"
        @theme.color_for("property")
      when ".json", ".gltf" then @theme.color_for("type")
      when ".yml", ".yaml", ".toml", ".lock"
        @theme.color_for("operator")
      when ".svg", ".xml", ".plist"
        @theme.color_for("keyword")
      when ".png", ".jpg", ".jpeg", ".bmp", ".tga", ".gif"
        @theme.color_for("constant")
      when ".md", ".markdown", ".sh", ".bash", ".zsh"
        @theme.color_for("string")
      else @theme.gutter_active_foreground
      end
    end
  end
end
