module Garnet::CodeEditor
  # A diagnostic in buffer byte offsets, ready to draw. `CodePane` converts
  # language-server diagnostics into these for the active buffer.
  record EditorDiagnostic, start_byte : Int32, end_byte : Int32, line : Int32,
    severity : LSP::Severity, message : String, source : String? = nil

  # A completion request the view wants a language server to answer: the
  # buffer, where the typed prefix starts and the cursor at the time.
  record CompletionRequest, buffer : CodeBuffer, prefix_start : Int32, cursor : Int32

  # Virtualized, Tree-Sitter syntax-highlighted code editor view built on Garnet UI.
  # Implements `Garnet::UI::TextInputHandler` for native keyboard, clipboard, tab,
  # escape, and shortcut routing, plus `Garnet::UI::WheelHandler` for 2D scrolling.
  class CodeEditorView
    include Garnet::UI::TextInputHandler

    alias U = Garnet::UI
    alias L = Garnet::Layout
    alias G = Garnet::Graphics

    private record CachedLine, text : String, spans_hash : UInt64, drawing : G::Drawing, width : Float32
    private record PopupRect, x : Float32, y : Float32, width : Float32, height : Float32, row_height : Float32
    private record WrapSegment, row : Int32, seg_index : Int32, start_rel : Int32, end_rel : Int32

    private class WrapLayout
      getter key : Tuple(UInt64, UInt64, Int32)
      getter segments : Array(WrapSegment)
      getter row_first : Array(Int32)
      getter row_count : Array(Int32)

      def initialize(@key, @segments, @row_first, @row_count)
      end
    end

    getter entity : Entity
    getter editor_surface : Entity
    getter status_right : Entity
    getter buffer : CodeBuffer?
    getter theme : SyntaxTheme
    getter autocomplete : AutocompleteEngine
    getter completion_items = [] of CompletionItem
    getter completion_index = 0
    getter scroll_y : Float32 = 0_f32
    getter scroll_x : Float32 = 0_f32
    getter? word_wrap : Bool = false
    getter? diagnostics_enabled : Bool = true
    getter? show_diagnostic_squiggles : Bool = true
    getter? show_diagnostic_markers : Bool = true
    getter? show_hover_diagnostics : Bool = true

    property on_save : Proc(CodeBuffer, Nil)?
    property on_buffer_change : Proc(CodeBuffer, Nil)?
    property on_shard_added : Proc(String, Nil)?
    property on_view_options_change : Proc(Nil)?

    # How long the pointer rests before a hover request.
    HOVER_DELAY = 350.milliseconds
    # Longest hover line shown before truncation.
    HOVER_COLUMNS = 110

    # Diagnostics for the current buffer, sorted by position.
    getter diagnostics = [] of EditorDiagnostic
    # Breakpoints toggled by clicking the gutter (shared with a debugger).
    property breakpoints : BreakpointStore? = nil
    # Zero-based line where the debugger is stopped in this buffer.
    property execution_line : Int32? = nil
    # Makes every click jump to the definition, as if the go-to-definition
    # modifier were held. A click with the platform command modifier (Cmd on
    # macOS, Ctrl elsewhere, `UI::Event#primary?`) does so on its own; this
    # remains for hosts that still mirror their key state here.
    property? definition_modifier : Bool = false
    # Whether a language server can answer completion requests for the
    # current buffer, so typing queues `#take_completion_request`.
    property? remote_completion : Bool = false
    # The hover text from a language server, shown with any diagnostics.
    getter hover_text : String? = nil

    @hover_point : Tuple(Float32, Float32)? = nil
    @hover_since : Time::Instant? = nil
    @hover_requested = false
    @hover_byte : Int32? = nil
    @hover_rect : PopupRect? = nil
    @pending_definition : Int32? = nil
    @pending_completion : CompletionRequest? = nil
    @remote_items = [] of CompletionItem
    @remote_key : Tuple(UInt64, Int32)? = nil
    @local_items = [] of CompletionItem

    @font : Garnet::Text::FontFamily
    @ui_font : Garnet::Text::FontFamily
    @font_size : Float32
    @line_height : Float32
    @ascent : Float32
    @char_width : Float32
    @gutter_width : Float32 = 30_f32
    @gutter_pad_x : Float32 = 8_f32
    @marker_width : Float32 = 16_f32
    @text_pad_x : Float32 = 12_f32
    @text_pad_y : Float32 = 8_f32

    @viewport_w : Float32 = 800_f32
    @viewport_h : Float32 = 500_f32
    @line_cache = {} of Int32 => CachedLine
    @wrap_line_cache = {} of Tuple(Int32, Int32, Int32) => CachedLine
    @wrap_layout : WrapLayout? = nil
    @highlights_key : Tuple(UInt64, UInt64, Int32, Int32)? = nil
    @highlights_cache = [] of TreeSitter::HighlightSpan
    @gutter_cache = {} of Tuple(Int32, Bool) => Tuple(G::Drawing, Float32)
    @status_bar : Entity
    @status_left : Entity
    @status_right : Entity
    @status_text : String = ""

    @completion_prefix_start : Int32 = 0
    @popup_rect : PopupRect? = nil

    @dragging = false
    @last_click_time : Time::Instant? = nil
    @last_click_pos : Tuple(Float32, Float32)? = nil
    @click_count = 0

    def initialize(@font : Garnet::Text::FontFamily, @ui_font : Garnet::Text::FontFamily = @font,
                   @font_size : Float32 = 13.5_f32, @theme : SyntaxTheme = SyntaxTheme.zed_one_dark,
                   @autocomplete : AutocompleteEngine = AutocompleteEngine.new)
      primary = @font.fonts.first
      metrics = primary.metrics
      @ascent = (metrics.ascender * @font_size).ceil
      @line_height = (@font_size * 1.48_f32).ceil
      @char_width = @font.font_for("M").shape("M", @font_size).advance_x.to_f32
      @char_width = @font_size * 0.6_f32 if @char_width <= 0.1_f32

      @entity = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :column, grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32),
        clip: true, rounded_clip: false))

      @editor_surface = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32),
        clip: true, rounded_clip: false))
      @status_bar = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, height: L::Length.points(26_f32),
          padding: 4_f32, gap: 8_f32, align: :center, shrink: 0_f32),
        clip: true, rounded_clip: false))
      @status_bar << U::BoxStyle.new(fill: @theme.status_background, top: U::Border.new(1_f32, @theme.gutter_border))
      @status_left = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, grow: 1_f32, min_width: 0_f32, basis: 0_f32,
          align: :center, gap: 8_f32),
        clip: true, rounded_clip: false))
      @status_right = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, align: :center, gap: 6_f32, shrink: 0_f32),
        clip: true, rounded_clip: false))
      @status_bar << @status_left
      @status_bar << @status_right

      @editor_surface << U::BoxStyle.new(fill: @theme.background)
      @editor_surface << U::Interactive.new
      @editor_surface << U::TextInputHost.new(self)
      @editor_surface << U::CursorHint.new(:text)
      @editor_surface << U::Semantics.new(:text_field, "Code Editor", test_id: "code-editor-surface")
      @editor_surface << U::WheelHandler.new do |_x, _y, dx, dy|
        handle_wheel(dx, dy)
      end
      @editor_surface << U::ContentPaint.new do |canvas, w, h|
        paint_editor(canvas, w, h)
      end

      @entity << @editor_surface
      @entity << @status_bar
      wire_pointer_events
      rebuild_status
    end

    def buffer=(buf : CodeBuffer?) : Nil
      return if @buffer.same?(buf)
      @buffer = buf
      @line_cache.clear
      @wrap_line_cache.clear
      @wrap_layout = nil
      @scroll_y = 0_f32
      @scroll_x = 0_f32
      @diagnostics = [] of EditorDiagnostic
      @execution_line = nil
      @pending_definition = nil
      @remote_items = [] of CompletionItem
      @remote_key = nil
      clear_hover
      dismiss_completion
      ensure_cursor_visible
      rebuild_status
    end

    def word_wrap=(enabled : Bool) : Bool
      return @word_wrap if @word_wrap == enabled
      anchor_row : Int32? = nil
      sub_px = 0_f32
      if (buf = @buffer) && buf.line_count > 0 && @line_height > 0_f32
        top_vis = (@scroll_y / @line_height).floor.to_i
        sub_px = @scroll_y - top_vis * @line_height
        if @word_wrap
          layout = ensure_wrap_layout(buf)
          if !layout.segments.empty?
            seg = layout.segments[top_vis.clamp(0, layout.segments.size - 1)]
            anchor_row = seg.row
            sub_px = 0_f32 if seg.seg_index > 0
          end
        else
          anchor_row = top_vis.clamp(0, buf.line_count - 1)
        end
      end

      @word_wrap = enabled
      @wrap_layout = nil
      @wrap_line_cache.clear
      @scroll_x = 0_f32 if enabled

      if (row = anchor_row) && (buf = @buffer)
        if enabled
          layout = ensure_wrap_layout(buf)
          if row < layout.row_first.size
            @scroll_y = layout.row_first[row] * @line_height + sub_px
          end
        else
          @scroll_y = row * @line_height + sub_px
        end
        clamp_scroll
      else
        ensure_cursor_visible
      end

      rebuild_status
      @on_view_options_change.try &.call
      @word_wrap
    end

    def toggle_word_wrap : Bool
      self.word_wrap = !@word_wrap
    end

    def diagnostics_enabled=(enabled : Bool) : Bool
      return @diagnostics_enabled if @diagnostics_enabled == enabled
      @diagnostics_enabled = enabled
      rebuild_status
      @on_view_options_change.try &.call
      @diagnostics_enabled
    end

    def show_diagnostic_squiggles=(enabled : Bool) : Bool
      return @show_diagnostic_squiggles if @show_diagnostic_squiggles == enabled
      @show_diagnostic_squiggles = enabled
      @on_view_options_change.try &.call
      @show_diagnostic_squiggles
    end

    def show_diagnostic_markers=(enabled : Bool) : Bool
      return @show_diagnostic_markers if @show_diagnostic_markers == enabled
      @show_diagnostic_markers = enabled
      @on_view_options_change.try &.call
      @show_diagnostic_markers
    end

    def show_hover_diagnostics=(enabled : Bool) : Bool
      return @show_hover_diagnostics if @show_hover_diagnostics == enabled
      @show_hover_diagnostics = enabled
      @on_view_options_change.try &.call
      @show_hover_diagnostics
    end

    def completion_open? : Bool
      !@completion_items.empty?
    end

    def value_text : String?
      @buffer.try(&.text)
    end

    def insert_text(value : String) : Bool
      buf = @buffer
      return false unless buf
      buf.insert(value)
      ensure_cursor_visible
      if !value.empty? && !value.includes?('\n') && completion_trigger_char?(value[-1])
        trigger_completion(explicit: false)
      else
        dismiss_completion
      end
      notify_change(buf)
      true
    end

    def handle_command(command : U::TextCommand, extend_selection : Bool) : Bool
      buf = @buffer
      return false unless buf

      if completion_open?
        case command
        when .up?
          @completion_index = (@completion_index - 1) % @completion_items.size
          return true
        when .down?
          @completion_index = (@completion_index + 1) % @completion_items.size
          return true
        when .newline?, .tab?
          return accept_completion
        when .escape?
          dismiss_completion
          return true
        end
      end

      case command
      when .left?
        buf.move_left(extend_selection)
        dismiss_completion
      when .right?
        buf.move_right(extend_selection)
        dismiss_completion
      when .word_left?
        buf.move_word_left(extend_selection)
        dismiss_completion
      when .word_right?
        buf.move_word_right(extend_selection)
        dismiss_completion
      when .up?
        buf.move_vertical(-1, extend_selection)
        dismiss_completion
      when .down?
        buf.move_vertical(1, extend_selection)
        dismiss_completion
      when .page_up?
        rows = {(@viewport_h / @line_height).to_i - 2, 1}.max
        buf.move_vertical(-rows, extend_selection)
        dismiss_completion
      when .page_down?
        rows = {(@viewport_h / @line_height).to_i - 2, 1}.max
        buf.move_vertical(rows, extend_selection)
        dismiss_completion
      when .home?
        buf.move_home(extend_selection)
        dismiss_completion
      when .end?
        buf.move_end(extend_selection)
        dismiss_completion
      when .document_start?
        buf.set_cursor(0, extend_selection)
        dismiss_completion
      when .document_end?
        buf.set_cursor(buf.text.bytesize, extend_selection)
        dismiss_completion
      when .select_all?
        buf.select_all
        dismiss_completion
      when .backspace?
        buf.backspace
        trigger_completion(explicit: false) if completion_open?
        notify_change(buf)
      when .delete?
        buf.delete_forward
        dismiss_completion
        notify_change(buf)
      when .newline?
        buf.newline
        dismiss_completion
        notify_change(buf)
      when .tab?
        buf.indent(outdent: false)
        dismiss_completion
        notify_change(buf)
      when .backtab?
        buf.indent(outdent: true)
        dismiss_completion
        notify_change(buf)
      when .undo?
        buf.undo
        dismiss_completion
        notify_change(buf)
      when .redo?
        buf.redo
        dismiss_completion
        notify_change(buf)
      when .toggle_comment?
        buf.toggle_comment
        dismiss_completion
        notify_change(buf)
      when .duplicate_line?
        buf.duplicate_line
        dismiss_completion
        notify_change(buf)
      when .save?
        if buf.save
          @on_save.try &.call(buf)
          notify_change(buf)
        end
      when .complete?
        trigger_completion(explicit: true)
      when .escape?
        if completion_open?
          dismiss_completion
        elsif buf.has_selection?
          buf.set_cursor(buf.cursor)
        else
          return false
        end
      else
        return false
      end

      ensure_cursor_visible
      rebuild_status
      true
    end

    def handle_escape : Bool
      if completion_open?
        dismiss_completion
        true
      elsif (buf = @buffer) && buf.has_selection?
        buf.set_cursor(buf.cursor)
        true
      else
        false
      end
    end

    def handle_tab(reverse : Bool) : Bool
      if !reverse && completion_open?
        return accept_completion
      end
      handle_command(reverse ? U::TextCommand::Backtab : U::TextCommand::Tab, false)
    end

    def copy_selection(&write : String ->) : Bool
      buf = @buffer
      return false unless buf
      if sel = buf.selected_text
        write.call(sel)
      else
        # Zed/VS Code convention: copy current line if nothing selected
        row, _ = buf.cursor_line_col
        write.call(buf.line_text(row) + "\n")
      end
      true
    end

    def cut_selection(&write : String ->) : Bool
      buf = @buffer
      return false unless buf
      if sel = buf.selected_text
        write.call(sel)
        buf.replace(buf.selection, "", coalescible: false)
        dismiss_completion
        ensure_cursor_visible
        notify_change(buf)
      end
      true
    end

    def trigger_completion(*, explicit : Bool = true) : Nil
      buf = @buffer
      unless buf
        dismiss_completion
        return
      end
      prefix_start, items = @autocomplete.complete(buf, explicit: explicit)
      @completion_prefix_start = prefix_start
      @local_items = items
      @completion_items = items
      @completion_index = 0
      queue_remote_completion(buf, prefix_start, explicit, items) if remote_completion? && !items.any? { |item| item.kind == "shd" }
      @popup_rect = nil if @completion_items.empty?
      rebuild_status
    end

    # Replaces the diagnostics drawn for the current buffer.
    def diagnostics=(list : Array(EditorDiagnostic)) : Nil
      @diagnostics = list.sort_by { |diag| {diag.start_byte, diag.severity.value} }
      rebuild_status
    end

    # Diagnostics on zero-based line *row*.
    def diagnostics_on_line(row : Int32) : Array(EditorDiagnostic)
      @diagnostics.select { |diag| diag.line == row }
    end

    # Diagnostics whose range covers byte *offset* (or, for empty ranges,
    # that start on the same line at or before it).
    def diagnostics_at(offset : Int32) : Array(EditorDiagnostic)
      @diagnostics.select do |diag|
        if diag.end_byte > diag.start_byte
          diag.start_byte <= offset && offset < diag.end_byte
        else
          buf = @buffer
          buf && buf.point_for_byte(offset).row == diag.line && diag.start_byte <= offset
        end
      end
    end

    # The view-local point of the top-left corner of byte *offset*'s glyph,
    # for anchoring host popups (and synthesizing pointer input in specs).
    def point_for_byte(offset : Int32) : Tuple(Float32, Float32)?
      buf = @buffer
      return unless buf
      row = buf.point_for_byte(offset.clamp(0, buf.text.bytesize)).row
      vis_row, rel_x = visual_pos_for_byte(buf, row, offset)
      x = @gutter_width + @text_pad_x - (@word_wrap ? 0_f32 : @scroll_x) + rel_x
      {x, @text_pad_y + vis_row * @line_height - @scroll_y}
    end

    # Requests a jump to the definition of the symbol at the cursor (bind
    # this to F12). The language integration picks it up through
    # `#take_definition_request`. Returns `false` without a buffer.
    def go_to_definition(offset : Int32? = nil) : Bool
      buf = @buffer
      return false unless buf
      @pending_definition = offset || buf.cursor
      true
    end

    # Takes the pending go-to-definition offset, if any.
    def take_definition_request : Int32?
      offset = @pending_definition
      @pending_definition = nil
      offset
    end

    # Takes the byte offset the pointer has rested over long enough for a
    # hover request, at most once per resting position.
    def take_hover_request(now : Time::Instant = Time.instant) : Int32?
      return if @hover_requested
      offset = resting_hover_byte(now)
      return unless offset
      @hover_requested = true
      offset
    end

    # Shows *text* from a language server for the hover at *offset*;
    # ignored when the pointer has moved on.
    def show_hover(offset : Int32, text : String?) : Nil
      return unless @hover_byte == offset
      @hover_text = text.try(&.strip).presence
    end

    # Rests the pointer over view-local point *x*, *y*, as a pointer move
    # does, without waiting for real input (used by hosts and specs).
    def hover_at(x : Float32, y : Float32, now : Time::Instant = Time.instant) : Nil
      point = {x, y}
      return if @hover_point == point
      clear_hover
      @hover_point = point
      @hover_since = now
    end

    # Hides the hover popup.
    def clear_hover : Nil
      @hover_point = nil
      @hover_since = nil
      @hover_requested = false
      @hover_byte = nil
      @hover_text = nil
      @hover_rect = nil
    end

    # The lines the hover popup shows: diagnostics under the pointer, then
    # the language server's hover text. Empty when nothing is shown.
    def hover_lines(now : Time::Instant = Time.instant) : Array(String)
      offset = resting_hover_byte(now)
      return [] of String unless offset
      lines = if @diagnostics_enabled && @show_hover_diagnostics
                diagnostics_at(offset).map { |diag| diagnostic_label(diag) }
              else
                [] of String
              end
      if text = @hover_text
        lines << "" unless lines.empty?
        lines.concat(text.lines.first(16))
      end
      lines.map { |line| line.size > HOVER_COLUMNS ? "#{line[0, HOVER_COLUMNS - 1]}…" : line }
    end

    # Takes the pending completion request for a language server, if any.
    def take_completion_request : CompletionRequest?
      request = @pending_completion
      @pending_completion = nil
      request
    end

    # Merges a language server's *items* for *request* into the popup,
    # opening it when local completion found nothing. Ignored when the
    # cursor left the completed word.
    def merge_completion(request : CompletionRequest, items : Array(CompletionItem)) : Nil
      buf = @buffer
      return unless buf && buf.same?(request.buffer)
      return unless buf.cursor >= request.prefix_start && buf.point_for_byte(buf.cursor).row == buf.point_for_byte(request.prefix_start).row
      @remote_items = items
      @remote_key = {buf.object_id, request.prefix_start}
      refresh_merged_completion(buf, request.prefix_start)
    end

    def sync_status : Nil
      rebuild_status
    end

    def dismiss_completion : Nil
      @completion_items = [] of CompletionItem
      @local_items = [] of CompletionItem
      @pending_completion = nil
      @completion_index = 0
      @popup_rect = nil
    end

    def accept_completion(index : Int32 = @completion_index) : Bool
      buf = @buffer
      return false unless buf && 0 <= index < @completion_items.size
      item = @completion_items[index]
      sb = @completion_prefix_start.clamp(0, buf.cursor)
      buf.replace(sb...buf.cursor, item.replacement, coalescible: false)
      finish_shard_completion(buf, item) if item.kind == "shd"
      dismiss_completion
      ensure_cursor_visible
      notify_change(buf)
      true
    end

    private def completion_trigger_char?(ch : Char) : Bool
      ch.alphanumeric? || ch == '_' || ch == '.' || ch == ':' || ch == '@' || ch == '"' || ch == '-' || ch == '/'
    end

    private def finish_shard_completion(buf : CodeBuffer, item : CompletionItem) : Nil
      if buf.cursor < buf.text.bytesize && buf.text.byte_at(buf.cursor) == '"'.ord
        buf.set_cursor(buf.cursor + 1)
      else
        buf.replace(buf.cursor...buf.cursor, "\"", coalescible: false)
      end
      if (shard = item.builtin_shard) && (root = @autocomplete.workspace_root)
        if ShardDependencies.ensure_dependency(root, shard, @autocomplete.builtin_shards)
          @on_shard_added.try &.call(shard)
        end
      end
    end

    def ensure_cursor_visible : Nil
      buf = @buffer
      return unless buf
      row, _ = buf.cursor_line_col
      vis_row, caret_x = visual_pos_for_byte(buf, row, buf.cursor)
      caret_top = @text_pad_y + vis_row * @line_height
      caret_bottom = caret_top + @line_height
      view_h = {@viewport_h, @line_height * 2}.max

      if caret_top < @scroll_y + @text_pad_y
        @scroll_y = {caret_top - @text_pad_y, 0_f32}.max
      elsif caret_bottom > @scroll_y + view_h - @text_pad_y
        @scroll_y = {caret_bottom - view_h + @text_pad_y, 0_f32}.max
      end
      clamp_scroll

      if @word_wrap
        @scroll_x = 0_f32
        return
      end
      text_w = {@viewport_w - @gutter_width - @text_pad_x * 2, 40_f32}.max
      if caret_x < @scroll_x
        @scroll_x = {caret_x - 24_f32, 0_f32}.max
      elsif caret_x > @scroll_x + text_w - 16_f32
        @scroll_x = caret_x - text_w + 32_f32
      end
      @scroll_x = {@scroll_x, 0_f32}.max
    end

    private def queue_remote_completion(buf : CodeBuffer, prefix_start : Int32, explicit : Bool,
                                        items : Array(CompletionItem)) : Nil
      member = prefix_start > 0 && {'.', ':'}.includes?(buf.text.byte_at(prefix_start - 1).chr)
      return if !explicit && !member && items.empty?
      if @remote_key == {buf.object_id, prefix_start}
        # Same word: re-rank the server's earlier answer as the prefix grows.
        refresh_merged_completion(buf, prefix_start)
      else
        @remote_items = [] of CompletionItem
        @remote_key = nil
        @pending_completion = CompletionRequest.new(buf, prefix_start, buf.cursor)
      end
    end

    private def refresh_merged_completion(buf : CodeBuffer, prefix_start : Int32) : Nil
      return if @remote_items.empty?
      @completion_prefix_start = prefix_start
      prefix = buf.cursor > prefix_start ? buf.text.byte_slice(prefix_start, buf.cursor - prefix_start) : ""
      @completion_items = @autocomplete.merge(@local_items, @remote_items, prefix)
      @completion_index = 0 if @completion_index >= @completion_items.size
      @popup_rect = nil if @completion_items.empty?
    end

    private def resting_hover_byte(now : Time::Instant) : Int32?
      buf = @buffer
      point = @hover_point
      since = @hover_since
      return unless buf && point && since && now - since >= HOVER_DELAY
      if cached = @hover_byte
        return cached
      end
      offset = text_byte_at(buf, point[0], point[1])
      @hover_byte = offset
      offset
    end

    # The byte under a point when it is over a word or a diagnostic, else nil.
    private def text_byte_at(buf : CodeBuffer, lx : Float32, ly : Float32) : Int32?
      return if lx < @gutter_width
      if @word_wrap
        layout = ensure_wrap_layout(buf)
        vis_row = ((ly + @scroll_y - @text_pad_y) / @line_height).floor.to_i
        return unless 0 <= vis_row < layout.segments.size
        seg = layout.segments[vis_row]
        offset = byte_at_point(buf, lx, ly)
        rel_x = lx - @gutter_width - @text_pad_x
        seg_w = measure_text(slice_expanded(buf.line_text(seg.row), seg.start_rel, seg.end_rel))
        return if rel_x > seg_w + @char_width
      else
        row = ((ly + @scroll_y - @text_pad_y) / @line_height).floor.to_i
        return unless 0 <= row < buf.line_count
        offset = byte_at_point(buf, lx, ly)
        rel_x = lx - @gutter_width - @text_pad_x + @scroll_x
        return if rel_x > x_for_byte(buf, row, buf.line_end(row)) + @char_width
      end
      word_start, word_end = buf.word_bounds_at(offset)
      return offset if word_end > word_start || (@diagnostics_enabled && @show_hover_diagnostics && !diagnostics_at(offset).empty?)
      nil
    end

    private def diagnostic_label(diag : EditorDiagnostic) : String
      prefix = diag.source.try { |src| "[#{src}] " } || ""
      "#{diag.severity}: #{prefix}#{diag.message.lines.first? || ""}"
    end

    private def gutter_click(buf : CodeBuffer, ly : Float32) : Nil
      store = @breakpoints
      path = buf.path
      return unless store && path
      row = if @word_wrap
              layout = ensure_wrap_layout(buf)
              vis_row = ((ly + @scroll_y - @text_pad_y) / @line_height).floor.to_i
              return unless 0 <= vis_row < layout.segments.size
              layout.segments[vis_row].row
            else
              r = ((ly + @scroll_y - @text_pad_y) / @line_height).floor.to_i
              return unless 0 <= r < buf.line_count
              r
            end
      store.toggle(path, row + 1)
    end

    private def notify_change(buf : CodeBuffer) : Nil
      rebuild_status
      @on_buffer_change.try &.call(buf)
    end

    private def wire_pointer_events : Nil
      state = @editor_surface[U::Interactive].state
      state.on(:pointer_down) do |event|
        if pos = event.local_position
          lx, ly = pos
          if hit_popup?(lx, ly)
            # Click inside autocomplete popup accepts item
            event.prevent_default
            next
          end
          dismiss_completion
          clear_hover
          if (buf = @buffer) && lx < @gutter_width
            gutter_click(buf, ly)
            event.prevent_default
            next
          end
          if (buf = @buffer) && (event.primary? || definition_modifier?)
            byte = byte_at_point(buf, lx, ly)
            buf.set_cursor(byte)
            go_to_definition(byte)
            rebuild_status
            next
          end
          if buf = @buffer
            now = Time.instant
            if (lt = @last_click_time) && (lp = @last_click_pos) &&
               (now - lt) < 380.milliseconds && (lx - lp[0]).abs < 6_f32 && (ly - lp[1]).abs < 6_f32
              @click_count = (@click_count % 3) + 1
            else
              @click_count = 1
            end
            @last_click_time = now
            @last_click_pos = {lx, ly}

            byte = byte_at_point(buf, lx, ly)
            case @click_count
            when 2
              buf.select_word_at(byte)
              @dragging = false
            when 3
              row = buf.point_for_byte(byte).row
              buf.select_line(row)
              @dragging = false
            else
              buf.set_cursor(byte, extend_selection: false)
              @dragging = true
            end
            ensure_cursor_visible
            rebuild_status
          end
        end
      end

      state.on(:pointer_move) do |event|
        if @dragging && (buf = @buffer) && (pos = event.local_position)
          byte = byte_at_point(buf, pos[0], pos[1])
          buf.set_cursor(byte, extend_selection: true)
          ensure_cursor_visible
          rebuild_status
        elsif pos = event.local_position
          hover_at(pos[0], pos[1])
        end
      end

      state.on(:hover_leave) do |_event|
        clear_hover
      end

      state.on(:pointer_up) do |_event|
        @dragging = false
      end

      state.on(:blur) do |_event|
        @dragging = false
        dismiss_completion
        clear_hover
      end
    end

    private def hit_popup?(lx : Float32, ly : Float32) : Bool
      rect = @popup_rect
      return false unless rect && completion_open?
      return false unless lx >= rect.x && lx <= rect.x + rect.width && ly >= rect.y && ly <= rect.y + rect.height
      idx = ((ly - rect.y - 4_f32) / rect.row_height).floor.to_i
      if 0 <= idx < @completion_items.size
        accept_completion(idx)
      end
      true
    end

    private def handle_wheel(dx : Float32, dy : Float32) : Tuple(Float32, Float32)
      return {0_f32, 0_f32} unless @buffer
      clear_hover
      old_y = @scroll_y
      old_x = @scroll_x
      @scroll_y += dy
      @scroll_x += dx unless @word_wrap
      clamp_scroll
      {@scroll_x - old_x, @scroll_y - old_y}
    end

    private def visual_line_count(buf : CodeBuffer) : Int32
      @word_wrap ? ensure_wrap_layout(buf).segments.size : buf.line_count
    end

    private def clamp_scroll : Nil
      buf = @buffer
      unless buf
        @scroll_y = 0_f32
        @scroll_x = 0_f32
        return
      end
      total_h = @text_pad_y * 2 + visual_line_count(buf) * @line_height + @line_height * 3
      max_y = {total_h - @viewport_h, 0_f32}.max
      @scroll_y = @scroll_y.clamp(0_f32, max_y)
      @scroll_x = @word_wrap ? 0_f32 : {@scroll_x, 0_f32}.max
    end

    private def wrap_columns : Int32
      avail = {@viewport_w - @gutter_width - @text_pad_x * 2_f32 - 12_f32, @char_width * 8_f32}.max
      (avail / @char_width).floor.to_i.clamp(8, 2000)
    end

    private def ensure_wrap_layout(buf : CodeBuffer) : WrapLayout
      cols = wrap_columns
      key = {buf.object_id, buf.revision, cols}
      if cached = @wrap_layout
        return cached if cached.key == key
      end
      segments = Array(WrapSegment).new(buf.line_count)
      row_first = Array(Int32).new(buf.line_count, 0)
      row_count = Array(Int32).new(buf.line_count, 1)
      buf.line_count.times do |row|
        row_first[row] = segments.size
        line = buf.line_text(row)
        if line.empty?
          segments << WrapSegment.new(row, 0, 0, 0)
          row_count[row] = 1
          next
        end
        seg_idx = 0
        seg_start = 0
        col = 0
        last_break_byte = -1
        cols_after_break = 0
        byte = 0
        line.each_char do |ch|
          ch_cols = ch == '\t' ? 2 : 1
          if col + ch_cols > cols && byte > seg_start
            if last_break_byte > seg_start
              segments << WrapSegment.new(row, seg_idx, seg_start, last_break_byte)
              seg_idx += 1
              seg_start = last_break_byte
              col = cols_after_break
              last_break_byte = -1
              cols_after_break = 0
            else
              segments << WrapSegment.new(row, seg_idx, seg_start, byte)
              seg_idx += 1
              seg_start = byte
              col = 0
              last_break_byte = -1
              cols_after_break = 0
            end
          end
          col += ch_cols
          byte += ch.bytesize
          if ch == ' ' || ch == '\t' || ch == ',' || ch == ';' || ch == ')' || ch == ']' || ch == '}' || ch == '/'
            last_break_byte = byte
            cols_after_break = 0
          elsif last_break_byte >= 0
            cols_after_break += ch_cols
          end
        end
        segments << WrapSegment.new(row, seg_idx, seg_start, line.bytesize)
        row_count[row] = seg_idx + 1
      end
      layout = WrapLayout.new(key, segments, row_first, row_count)
      @wrap_layout = layout
      layout
    end

    private def visual_pos_for_byte(buf : CodeBuffer, row : Int32, byte_offset : Int32) : Tuple(Int32, Float32)
      return {row, x_for_byte(buf, row, byte_offset)} unless @word_wrap
      layout = ensure_wrap_layout(buf)
      clamped_row = row.clamp(0, buf.line_count - 1)
      sb = buf.line_start(clamped_row)
      line = buf.line_text(clamped_row)
      rel = (byte_offset - sb).clamp(0, line.bytesize)
      first = layout.row_first[clamped_row]
      count = layout.row_count[clamped_row]
      chosen = first + count - 1
      count.times do |i|
        seg = layout.segments[first + i]
        if rel < seg.end_rel || i == count - 1
          chosen = first + i
          break
        end
      end
      seg = layout.segments[chosen]
      prefix = slice_expanded(line, seg.start_rel, rel)
      {chosen, measure_text(prefix)}
    end

    private def byte_at_point(buf : CodeBuffer, lx : Float32, ly : Float32) : Int32
      if @word_wrap
        layout = ensure_wrap_layout(buf)
        vis_row = ((ly + @scroll_y - @text_pad_y) / @line_height).floor.to_i.clamp(0, layout.segments.size - 1)
        seg = layout.segments[vis_row]
        sb = buf.line_start(seg.row)
        rel_x = lx - @gutter_width - @text_pad_x
        return sb + seg.start_rel if rel_x <= 0_f32
        line = buf.line_text(seg.row)
        slice = seg.end_rel > seg.start_rel ? line.byte_slice(seg.start_rel, seg.end_rel - seg.start_rel) : ""
        return sb + seg.start_rel if slice.empty?
        x = 0_f32
        byte = 0
        slice.each_char do |ch|
          seg_str = ch == '\t' ? "  " : ch.to_s
          w = measure_text(seg_str)
          if rel_x < x + w * 0.5_f32
            return sb + seg.start_rel + byte
          end
          x += w
          byte += ch.bytesize
        end
        return sb + seg.end_rel
      end
      row = ((ly + @scroll_y - @text_pad_y) / @line_height).floor.to_i.clamp(0, buf.line_count - 1)
      rel_x = lx - @gutter_width - @text_pad_x + @scroll_x
      sb = buf.line_start(row)
      return sb if rel_x <= 0_f32

      line = buf.line_text(row)
      return sb if line.empty?

      # Walk character advances using shaped glyph runs so click matches rendered text
      x = 0_f32
      byte = 0
      line.each_char do |ch|
        seg = ch == '\t' ? "  " : ch.to_s
        w = measure_text(seg)
        if rel_x < x + w * 0.5_f32
          return sb + byte
        end
        x += w
        byte += ch.bytesize
      end
      sb + line.bytesize
    end

    private def x_for_byte(buf : CodeBuffer, row : Int32, byte_offset : Int32) : Float32
      sb = buf.line_start(row)
      eb = buf.line_end(row)
      target = byte_offset.clamp(sb, eb)
      return 0_f32 if target <= sb
      prefix = buf.text.byte_slice(sb, target - sb)
      expanded = prefix.includes?('\t') ? prefix.gsub('\t', "  ") : prefix
      measure_text(expanded)
    end

    private def measure_text(str : String) : Float32
      return 0_f32 if str.empty?
      font = @font.font_for(str)
      font.shape(str, @font_size).advance_x.to_f32
    end

    private def paint_editor(canvas : G::Recorder, w : Float32, h : Float32) : Nil
      @viewport_w = w
      @viewport_h = h
      buf = @buffer
      unless buf
        msg = "Select a file from the navigator to edit"
        lbl = U::Label.new(msg, @ui_font, 14_f32, @theme.gutter_active_foreground)
        tw = lbl.paragraph(w).width
        canvas.save do
          canvas.translate({(w - tw) * 0.5_f32, 16_f32}.max, {(h - 20_f32) * 0.5_f32, 16_f32}.max)
          canvas.draw(lbl.drawing(w, @theme.gutter_active_foreground))
        end
        return
      end

      last_line_num = {buf.line_count, 1}.max
      _, last_num_w = gutter_entry(last_line_num, false)
      marker_pad = has_gutter_markers?(buf) ? @marker_width : 0_f32
      @gutter_width = (marker_pad + @gutter_pad_x * 2_f32 + last_num_w).ceil
      clamp_scroll

      if @word_wrap
        paint_editor_wrapped(canvas, buf, w, h)
        return
      end

      first_line = {((@scroll_y - @text_pad_y) / @line_height).floor.to_i, 0}.max
      visible_count = (h / @line_height).ceil.to_i + 2
      last_line = {first_line + visible_count, buf.line_count - 1}.min

      cursor_row, _ = buf.cursor_line_col
      focused = @editor_surface[U::Interactive].state.focused?
      sel = buf.selection
      bracket_pair = focused ? buf.matching_bracket : nil

      # 1. Active line highlight across text area
      if cursor_row >= first_line && cursor_row <= last_line
        ay = @text_pad_y + cursor_row * @line_height - @scroll_y
        fill_rect(canvas, @gutter_width, ay, {w - @gutter_width, 0_f32}.max, @line_height, @theme.active_line)
      end

      # 1b. Debugger execution line
      if (exec = @execution_line) && exec >= first_line && exec <= last_line
        ey = @text_pad_y + exec * @line_height - @scroll_y
        fill_rect(canvas, @gutter_width, ey, {w - @gutter_width, 0_f32}.max, @line_height, @theme.execution_line)
      end

      # 2. Query Tree-Sitter highlights ONLY for the visible line range (cached per buffer revision + range).
      spans = cached_highlights(buf, first_line, last_line)

      # 3. Draw selection, matching brackets, and highlighted code lines
      text_origin_x = @gutter_width + @text_pad_x - @scroll_x
      max_line_w = 0_f32
      span_idx = 0

      (first_line..last_line).each do |row|
        ly = @text_pad_y + row * @line_height - @scroll_y
        sb = buf.line_start(row)
        eb = buf.line_end(row)

        # Selection highlight on this line
        if sel.begin < sel.end && sel.end > sb && sel.begin <= eb
          sel_s = {sel.begin, sb}.max
          sel_e = {sel.end, eb}.min
          sx1 = text_origin_x + x_for_byte(buf, row, sel_s)
          sx2 = text_origin_x + x_for_byte(buf, row, sel_e)
          sx2 += @char_width * 0.55_f32 if sel.end > eb
          if sx2 > sx1
            clamped_x1 = {sx1, @gutter_width}.max
            fill_rect(canvas, clamped_x1, ly, {sx2 - clamped_x1, 0_f32}.max, @line_height, @theme.selection)
          end
        end

        # Matching bracket highlights on this line
        if bp = bracket_pair
          bp.each do |bpos|
            if bpos >= sb && bpos < eb
              bx = text_origin_x + x_for_byte(buf, row, bpos)
              if bx + @char_width > @gutter_width
                fill_rect(canvas, bx, ly + 1_f32, @char_width, @line_height - 2_f32, @theme.matching_bracket)
              end
            end
          end
        end

        # Advance span pointer to spans intersecting this line
        while span_idx < spans.size && spans[span_idx].end_byte <= sb
          span_idx += 1
        end
        line_spans = [] of TreeSitter::HighlightSpan
        si = span_idx
        while si < spans.size && spans[si].start_byte < eb
          line_spans << spans[si]
          si += 1
        end

        line_str = buf.line_text(row)
        cached = render_line_cached(row, line_str, sb, eb, line_spans)
        max_line_w = cached.width if cached.width > max_line_w
        if !line_str.empty?
          canvas.save do
            canvas.translate(text_origin_x, ly)
            canvas.draw(cached.drawing)
          end
        end
      end

      # 3b. Diagnostic underlines
      if @diagnostics_enabled && @show_diagnostic_squiggles
        paint_diagnostic_underlines(canvas, buf, first_line, last_line, text_origin_x)
      end

      # 4. Caret bar
      caret_x = text_origin_x + x_for_byte(buf, cursor_row, buf.cursor)
      caret_y = @text_pad_y + cursor_row * @line_height - @scroll_y
      if focused && caret_x >= @gutter_width - 1_f32 && caret_y + @line_height >= 0_f32 && caret_y <= h
        fill_rect(canvas, caret_x, caret_y + 1_f32, 2_f32, @line_height - 2_f32, @theme.caret)
      end

      # 5. Gutter background, border, and right-aligned line numbers (drawn over horizontal scroll!)
      fill_rect(canvas, 0_f32, 0_f32, @gutter_width, h, @theme.gutter_background)
      fill_rect(canvas, @gutter_width - 1_f32, 0_f32, 1_f32, h, @theme.gutter_border)
      if cursor_row >= first_line && cursor_row <= last_line
        ay = @text_pad_y + cursor_row * @line_height - @scroll_y
        fill_rect(canvas, 0_f32, ay, @gutter_width - 1_f32, @line_height, @theme.active_line)
      end

      (first_line..last_line).each do |row|
        ly = @text_pad_y + row * @line_height - @scroll_y
        num = row + 1
        active = row == cursor_row
        drawing, num_w = gutter_entry(num, active)
        gx = @gutter_width - @gutter_pad_x - num_w
        canvas.save do
          canvas.translate(gx, ly)
          canvas.draw(drawing)
        end
      end

      # 5b. Breakpoint, diagnostic and execution markers in the gutter lane
      paint_gutter_markers(canvas, buf, first_line, last_line)

      # 6. Scrollbar thumb (vertical)
      total_h = @text_pad_y * 2 + buf.line_count * @line_height + @line_height * 3
      if total_h > h && h > 24_f32
        thumb_h = {(h / total_h) * h, 28_f32}.max
        max_scroll = {total_h - h, 1_f32}.max
        thumb_y = (@scroll_y / max_scroll) * (h - thumb_h)
        fill_rect(canvas, w - 8_f32, thumb_y, 6_f32, thumb_h, @theme.scrollbar_thumb)
      end

      # 7. Autocomplete popup anchored to caret
      if focused && completion_open?
        paint_completion_popup(canvas, caret_x, caret_y, w, h)
      else
        @popup_rect = nil
      end

      # 8. Hover popup (diagnostics and language-server hover text)
      paint_hover_popup(canvas, buf, text_origin_x, w, h)
    end

    private def paint_editor_wrapped(canvas : G::Recorder, buf : CodeBuffer, w : Float32, h : Float32) : Nil
      layout = ensure_wrap_layout(buf)
      total_vis = layout.segments.size
      return if total_vis == 0

      first_vis = {((@scroll_y - @text_pad_y) / @line_height).floor.to_i, 0}.max
      visible_count = (h / @line_height).ceil.to_i + 2
      last_vis = {first_vis + visible_count, total_vis - 1}.min

      first_logical = layout.segments[first_vis].row
      last_logical = layout.segments[last_vis].row

      cursor_row, _ = buf.cursor_line_col
      focused = @editor_surface[U::Interactive].state.focused?
      sel = buf.selection
      bracket_pair = focused ? buf.matching_bracket : nil
      text_origin_x = @gutter_width + @text_pad_x
      cols = layout.key[2]

      # 1. Active line and debugger execution line highlights
      (first_vis..last_vis).each do |vis_idx|
        seg = layout.segments[vis_idx]
        ly = @text_pad_y + vis_idx * @line_height - @scroll_y
        if seg.row == cursor_row
          fill_rect(canvas, @gutter_width, ly, {w - @gutter_width, 0_f32}.max, @line_height, @theme.active_line)
        end
        if (exec = @execution_line) && seg.row == exec
          fill_rect(canvas, @gutter_width, ly, {w - @gutter_width, 0_f32}.max, @line_height, @theme.execution_line)
        end
      end

      # 2. Query Tree-Sitter highlights once for visible logical lines (cached per buffer revision + range).
      spans = cached_highlights(buf, first_logical, last_logical)
      span_idx = 0

      # 3. Draw selection, matching brackets, and wrapped highlighted code lines
      (first_vis..last_vis).each do |vis_idx|
        seg = layout.segments[vis_idx]
        row = seg.row
        ly = @text_pad_y + vis_idx * @line_height - @scroll_y
        sb = buf.line_start(row)
        eb = buf.line_end(row)
        seg_sb = sb + seg.start_rel
        seg_eb = sb + seg.end_rel
        line_str = buf.line_text(row)
        is_last_seg = seg.seg_index == layout.row_count[row] - 1

        # Selection highlight on this visual segment
        if sel.begin < sel.end && sel.end > seg_sb && sel.begin <= seg_eb
          sel_s = {sel.begin, seg_sb}.max
          sel_e = {sel.end, seg_eb}.min
          sx1 = text_origin_x + measure_text(slice_expanded(line_str, seg.start_rel, sel_s - sb))
          sx2 = text_origin_x + measure_text(slice_expanded(line_str, seg.start_rel, sel_e - sb))
          sx2 += @char_width * 0.55_f32 if is_last_seg && sel.end > eb
          if sx2 > sx1
            clamped_x1 = {sx1, @gutter_width}.max
            fill_rect(canvas, clamped_x1, ly, {sx2 - clamped_x1, 0_f32}.max, @line_height, @theme.selection)
          end
        end

        # Matching bracket highlights on this visual segment
        if bp = bracket_pair
          bp.each do |bpos|
            if bpos >= seg_sb && bpos < seg_eb
              bx = text_origin_x + measure_text(slice_expanded(line_str, seg.start_rel, bpos - sb))
              if bx + @char_width > @gutter_width
                fill_rect(canvas, bx, ly + 1_f32, @char_width, @line_height - 2_f32, @theme.matching_bracket)
              end
            end
          end
        end

        # Collect highlight spans intersecting this visual segment
        while span_idx < spans.size && spans[span_idx].end_byte <= sb
          span_idx += 1
        end
        seg_spans = [] of TreeSitter::HighlightSpan
        si = span_idx
        while si < spans.size && spans[si].start_byte < seg_eb
          seg_spans << spans[si] if spans[si].end_byte > seg_sb
          si += 1
        end

        if seg.end_rel > seg.start_rel
          cached = render_wrap_segment_cached(row, seg.seg_index, cols, line_str, sb, seg.start_rel, seg.end_rel, seg_spans)
          canvas.save do
            canvas.translate(text_origin_x, ly)
            canvas.draw(cached.drawing)
          end
        end
      end

      # 3b. Diagnostic underlines (wrapped across segments)
      if @diagnostics_enabled && @show_diagnostic_squiggles
        @diagnostics.each do |diag|
          next if diag.line > last_logical
          last_row = buf.point_for_byte({diag.end_byte, diag.start_byte}.max).row
          next if last_row < first_logical
          (diag.line..last_row).each do |row|
            next unless first_logical <= row <= last_logical
            sb = buf.line_start(row)
            eb = buf.line_end(row)
            from = diag.start_byte.clamp(sb, eb)
            to = diag.end_byte.clamp(sb, eb)
            line_str = buf.line_text(row)
            first_row_vis = layout.row_first[row]
            layout.row_count[row].times do |si|
              vis_idx = first_row_vis + si
              next unless first_vis <= vis_idx <= last_vis
              seg = layout.segments[vis_idx]
              seg_sb = sb + seg.start_rel
              seg_eb = sb + seg.end_rel
              if to > from
                next if to <= seg_sb || from >= seg_eb
                s_from = {from, seg_sb}.max
                s_to = {to, seg_eb}.min
                x1 = text_origin_x + measure_text(slice_expanded(line_str, seg.start_rel, s_from - sb))
                x2 = text_origin_x + measure_text(slice_expanded(line_str, seg.start_rel, s_to - sb))
              else
                next unless from >= seg_sb && (from < seg_eb || si == layout.row_count[row] - 1)
                x1 = text_origin_x + measure_text(slice_expanded(line_str, seg.start_rel, from - sb))
                x2 = x1 + @char_width
              end
              paint_squiggle_span(canvas, x1, x2, @text_pad_y + (vis_idx + 1) * @line_height - @scroll_y - 3_f32, diag.severity)
            end
          end
        end
      end

      # 4. Caret bar
      caret_vis, caret_rel_x = visual_pos_for_byte(buf, cursor_row, buf.cursor)
      caret_x = text_origin_x + caret_rel_x
      caret_y = @text_pad_y + caret_vis * @line_height - @scroll_y
      if focused && caret_x >= @gutter_width - 1_f32 && caret_y + @line_height >= 0_f32 && caret_y <= h
        fill_rect(canvas, caret_x, caret_y + 1_f32, 2_f32, @line_height - 2_f32, @theme.caret)
      end

      # 5. Gutter background, border, and right-aligned line numbers on first segment only
      fill_rect(canvas, 0_f32, 0_f32, @gutter_width, h, @theme.gutter_background)
      fill_rect(canvas, @gutter_width - 1_f32, 0_f32, 1_f32, h, @theme.gutter_border)
      (first_vis..last_vis).each do |vis_idx|
        seg = layout.segments[vis_idx]
        ly = @text_pad_y + vis_idx * @line_height - @scroll_y
        if seg.row == cursor_row
          fill_rect(canvas, 0_f32, ly, @gutter_width - 1_f32, @line_height, @theme.active_line)
        end
        next unless seg.seg_index == 0
        drawing, num_w = gutter_entry(seg.row + 1, seg.row == cursor_row)
        gx = @gutter_width - @gutter_pad_x - num_w
        canvas.save do
          canvas.translate(gx, ly)
          canvas.draw(drawing)
        end
      end

      # 5b. Breakpoint, diagnostic, and execution markers on first visual segment of each row
      paint_gutter_markers_wrapped(canvas, buf, layout, first_vis, last_vis, first_logical, last_logical)

      # 6. Scrollbar thumb (vertical)
      total_h = @text_pad_y * 2 + total_vis * @line_height + @line_height * 3
      if total_h > h && h > 24_f32
        thumb_h = {(h / total_h) * h, 28_f32}.max
        max_scroll = {total_h - h, 1_f32}.max
        thumb_y = (@scroll_y / max_scroll) * (h - thumb_h)
        fill_rect(canvas, w - 8_f32, thumb_y, 6_f32, thumb_h, @theme.scrollbar_thumb)
      end

      # 7. Autocomplete popup anchored to caret
      if focused && completion_open?
        paint_completion_popup(canvas, caret_x, caret_y, w, h)
      else
        @popup_rect = nil
      end

      # 8. Hover popup
      paint_hover_popup(canvas, buf, text_origin_x, w, h)
    end

    private def render_wrap_segment_cached(row : Int32, seg_index : Int32, cols : Int32, line_str : String,
                                           sb : Int32, start_rel : Int32, end_rel : Int32,
                                           spans : Array(TreeSitter::HighlightSpan)) : CachedLine
      seg_text = line_str.byte_slice(start_rel, end_rel - start_rel)
      seg_sb = sb + start_rel
      seg_eb = sb + end_rel
      h = 14695981039346656037_u64
      spans.each do |s|
        cs = {s.start_byte, seg_sb}.max
        ce = {s.end_byte, seg_eb}.min
        next if ce <= cs
        h = (h ^ (cs - seg_sb).to_u64) &* 1099511628211_u64
        h = (h ^ (ce - seg_sb).to_u64) &* 1099511628211_u64
        h = (h ^ s.capture.hash.to_u64) &* 1099511628211_u64
      end

      cache_key = {row, seg_index, cols}
      if cached = @wrap_line_cache[cache_key]?
        return cached if cached.text == seg_text && cached.spans_hash == h
      end
      @wrap_line_cache.clear if @wrap_line_cache.size > 512

      x = 0_f32
      drawing = G::Drawing.record do |rec|
        pos = seg_sb
        spans.each do |s|
          cs = {s.start_byte, pos}.max
          ce = {s.end_byte, seg_eb}.min
          next if ce <= cs
          if cs > pos
            seg = slice_expanded(line_str, pos - sb, cs - sb)
            x = draw_segment(rec, seg, x, @theme.foreground)
          end
          seg = slice_expanded(line_str, cs - sb, ce - sb)
          x = draw_segment(rec, seg, x, @theme.color_for(s.capture))
          pos = ce
        end
        if pos < seg_eb
          seg = slice_expanded(line_str, pos - sb, seg_eb - sb)
          x = draw_segment(rec, seg, x, @theme.foreground)
        end
      end
      entry = CachedLine.new(seg_text, h, drawing, x)
      @wrap_line_cache[cache_key] = entry
      entry
    end

    private def paint_squiggle_span(canvas : G::Recorder, x1 : Float32, x2 : Float32, y : Float32, severity : LSP::Severity) : Nil
      x1 = {x1, @gutter_width}.max
      return if x2 <= x1
      color = @theme.diagnostic_color(severity)
      step = 3_f32
      x = x1
      up = false
      while x < x2
        seg = {step, x2 - x}.min
        fill_rect(canvas, x, up ? y : y + 1_f32, seg, 1.5_f32, color)
        x += step
        up = !up
      end
    end

    private def paint_gutter_markers_wrapped(canvas : G::Recorder, buf : CodeBuffer, layout : WrapLayout,
                                             first_vis : Int32, last_vis : Int32,
                                             first_logical : Int32, last_logical : Int32) : Nil
      worst = {} of Int32 => LSP::Severity
      if @diagnostics_enabled && @show_diagnostic_markers
        @diagnostics.each do |diag|
          next unless first_logical <= diag.line <= last_logical
          current = worst[diag.line]?
          worst[diag.line] = diag.severity if current.nil? || diag.severity.value < current.value
        end
      end
      bp_lines = buf.path.try { |path| @breakpoints.try(&.lines(path)) } || [] of Int32
      radius = {@line_height * 0.26_f32, 5_f32}.min
      cx = @marker_width * 0.5_f32 + 1_f32
      (first_vis..last_vis).each do |vis_idx|
        seg = layout.segments[vis_idx]
        next unless seg.seg_index == 0
        row = seg.row
        cy = @text_pad_y + vis_idx * @line_height - @scroll_y + @line_height * 0.5_f32
        if bp_lines.includes?(row + 1)
          canvas.fill(Garnet::Vector::Path.circle(cx, cy, radius), @theme.breakpoint)
        elsif severity = worst[row]?
          fill_rect(canvas, cx - 1.5_f32, cy - radius, 3_f32, radius * 2_f32, @theme.diagnostic_color(severity))
        end
        if row == @execution_line
          arrow = Garnet::Vector::Path.build do |path|
            path.move_to(cx - radius, cy - radius)
            path.line_to(cx + radius + 1_f32, cy)
            path.line_to(cx - radius, cy + radius)
            path.close
          end
          canvas.fill(arrow, @theme.execution_marker)
        end
      end
    end

    private def paint_diagnostic_underlines(canvas : G::Recorder, buf : CodeBuffer, first_line : Int32,
                                            last_line : Int32, text_origin_x : Float32) : Nil
      @diagnostics.each do |diag|
        next if diag.line > last_line
        last_row = buf.point_for_byte({diag.end_byte, diag.start_byte}.max).row
        next if last_row < first_line
        (diag.line..last_row).each do |row|
          next unless first_line <= row <= last_line
          paint_underline_row(canvas, buf, diag, row, text_origin_x)
        end
      end
    end

    private def paint_underline_row(canvas : G::Recorder, buf : CodeBuffer, diag : EditorDiagnostic,
                                    row : Int32, text_origin_x : Float32) : Nil
      sb = buf.line_start(row)
      eb = buf.line_end(row)
      from = diag.start_byte.clamp(sb, eb)
      to = diag.end_byte.clamp(sb, eb)
      x1 = text_origin_x + x_for_byte(buf, row, from)
      x2 = to > from ? text_origin_x + x_for_byte(buf, row, to) : x1 + @char_width
      y = @text_pad_y + (row + 1) * @line_height - @scroll_y - 3_f32
      paint_squiggle_span(canvas, x1, x2, y, diag.severity)
    end

    private def paint_gutter_markers(canvas : G::Recorder, buf : CodeBuffer, first_line : Int32, last_line : Int32) : Nil
      worst = {} of Int32 => LSP::Severity
      if @diagnostics_enabled && @show_diagnostic_markers
        @diagnostics.each do |diag|
          next unless first_line <= diag.line <= last_line
          current = worst[diag.line]?
          worst[diag.line] = diag.severity if current.nil? || diag.severity.value < current.value
        end
      end
      bp_lines = buf.path.try { |path| @breakpoints.try(&.lines(path)) } || [] of Int32
      radius = {@line_height * 0.26_f32, 5_f32}.min
      cx = @marker_width * 0.5_f32 + 1_f32
      (first_line..last_line).each do |row|
        cy = @text_pad_y + row * @line_height - @scroll_y + @line_height * 0.5_f32
        if bp_lines.includes?(row + 1)
          canvas.fill(Garnet::Vector::Path.circle(cx, cy, radius), @theme.breakpoint)
        elsif severity = worst[row]?
          fill_rect(canvas, cx - 1.5_f32, cy - radius, 3_f32, radius * 2_f32, @theme.diagnostic_color(severity))
        end
        if row == @execution_line
          arrow = Garnet::Vector::Path.build do |path|
            path.move_to(cx - radius, cy - radius)
            path.line_to(cx + radius + 1_f32, cy)
            path.line_to(cx - radius, cy + radius)
            path.close
          end
          canvas.fill(arrow, @theme.execution_marker)
        end
      end
    end

    private def cached_highlights(buf : CodeBuffer, first_line : Int32, last_line : Int32) : Array(TreeSitter::HighlightSpan)
      key = {buf.object_id, buf.revision, first_line, last_line}
      return @highlights_cache if @highlights_key == key
      @highlights_key = key
      @highlights_cache = buf.highlights_for_lines(first_line, last_line)
    end

    private record HoverDiagBlock, diag : EditorDiagnostic, badge : String, color : Garnet::Color,
      badge_w : Float32, source : String?, source_w : Float32, wrapped_lines : Array(String), height : Float32

    private record HoverDocLine, text : String, code : Bool

    private def paint_hover_popup(canvas : G::Recorder, buf : CodeBuffer, text_origin_x : Float32,
                                  w : Float32, h : Float32) : Nil
      offset = resting_hover_byte(Time.instant)
      unless offset
        @hover_rect = nil
        return
      end
      diags = if @diagnostics_enabled && @show_hover_diagnostics
                diagnostics_at(offset)
              else
                [] of EditorDiagnostic
              end
      doc = @hover_text
      if diags.empty? && doc.nil?
        @hover_rect = nil
        return
      end

      max_w = {w - @gutter_width - 16_f32, 220_f32}.max.clamp(220_f32, 480_f32)
      pad_x = 12_f32
      pad_y = 10_f32
      body_size = 12_f32
      body_row_h = 17_f32
      badge_size = 10_f32
      badge_h = 18_f32
      source_size = 10.5_f32
      diag_indent = 10_f32 # 3px severity accent bar + 7px gap
      diag_text_max_w = {max_w - pad_x * 2 - diag_indent, 140_f32}.max
      doc_text_max_w = {max_w - pad_x * 2, 140_f32}.max

      # Measure and lay out diagnostic cards.
      blocks = [] of HoverDiagBlock
      content_w = 0_f32
      diags.each do |diag|
        badge = severity_badge_label(diag.severity)
        color = @theme.diagnostic_color(diag.severity)
        badge_w = measure_ui(badge, badge_size) + 12_f32
        src = diag.source
        src_w = src ? measure_ui(src, source_size) : 0_f32
        header_w = diag_indent + badge_w + (src ? 10_f32 + src_w : 0_f32)
        content_w = header_w if header_w > content_w

        wrapped = wrap_hover_text(diag.message, diag_text_max_w, body_size, @ui_font, max_lines: 8)
        wrapped.each do |wl|
          lw = diag_indent + measure_ui(wl, body_size)
          content_w = lw if lw > content_w
        end
        block_h = badge_h + 5_f32 + {wrapped.size, 1}.max * body_row_h
        blocks << HoverDiagBlock.new(diag, badge, color, badge_w, src, src_w, wrapped, block_h)
      end

      # Measure and lay out optional LSP hover documentation.
      doc_lines = [] of HoverDocLine
      if raw_doc = doc
        in_code = false
        raw_doc.each_line do |raw_line|
          stripped = raw_line.strip
          if stripped.starts_with?("```")
            in_code = !in_code
            next
          end
          break if doc_lines.size >= 16
          if stripped.empty?
            doc_lines << HoverDocLine.new("", false) unless doc_lines.empty? || doc_lines.last.text.empty?
            next
          end
          font_fam = in_code ? @font : @ui_font
          fsize = in_code ? 11.5_f32 : body_size
          wrap_hover_text(raw_line, doc_text_max_w - (in_code ? 12_f32 : 0_f32), fsize, font_fam, max_lines: 16 - doc_lines.size).each do |wl|
            break if doc_lines.size >= 16
            doc_lines << HoverDocLine.new(wl, in_code)
            lw = measure_text_family(wl, fsize, font_fam) + (in_code ? 12_f32 : 0_f32)
            content_w = lw if lw > content_w
          end
        end
        while !doc_lines.empty? && doc_lines.last.text.empty?
          doc_lines.pop
        end
      end

      popup_w = (content_w + pad_x * 2).clamp(180_f32, max_w)
      popup_h = pad_y * 2
      blocks.each_with_index do |blk, idx|
        popup_h += blk.height
        popup_h += 13_f32 if idx + 1 < blocks.size
      end
      unless doc_lines.empty?
        popup_h += 13_f32 unless blocks.empty?
        doc_lines.each do |dl|
          popup_h += dl.text.empty? ? 8_f32 : body_row_h
        end
      end

      row = buf.point_for_byte(offset).row
      vis_row, rel_x = visual_pos_for_byte(buf, row, offset)
      anchor_x = text_origin_x + rel_x
      line_top = @text_pad_y + vis_row * @line_height - @scroll_y
      px = anchor_x.clamp(@gutter_width + 6_f32, {w - popup_w - 8_f32, @gutter_width + 6_f32}.max)
      py = line_top - popup_h - 6_f32
      py = line_top + @line_height + 6_f32 if py < 6_f32
      if py + popup_h > h - 6_f32
        py = {h - popup_h - 6_f32, 6_f32}.max
      end
      @hover_rect = PopupRect.new(px, py, popup_w, popup_h, body_row_h)

      # Soft layered drop shadow + rounded elevated popover card.
      shadow_outer = Garnet::Vector::Path.round_rect(px - 1_f32, py + 4_f32, popup_w + 2_f32, popup_h + 2_f32, 8_f32)
      shadow_inner = Garnet::Vector::Path.round_rect(px, py + 2_f32, popup_w, popup_h + 1_f32, 7_f32)
      canvas.fill(shadow_outer, Garnet::Color.new(0_f32, 0_f32, 0_f32, 0.24_f32))
      canvas.fill(shadow_inner, Garnet::Color.new(0_f32, 0_f32, 0_f32, 0.22_f32))

      card = Garnet::Vector::Path.round_rect(px, py, popup_w, popup_h, 7_f32)
      canvas.fill(card, @theme.popup_background)
      canvas.stroke(card, @theme.popup_border, Garnet::Vector::Stroke.new(width: 1.0))

      cy = py + pad_y

      # Diagnostic sections.
      blocks.each_with_index do |blk, idx|
        # Left severity accent strip.
        accent = Garnet::Vector::Path.round_rect(px + pad_x, cy + 1_f32, 3_f32, blk.height - 2_f32, 1.5_f32)
        canvas.fill(accent, blk.color)

        bx = px + pad_x + diag_indent
        # Severity badge pill.
        pill = Garnet::Vector::Path.round_rect(bx, cy, blk.badge_w, badge_h, 4_f32)
        canvas.fill(pill, blk.color.with_alpha(0.16_f32))
        canvas.stroke(pill, blk.color.with_alpha(0.35_f32), Garnet::Vector::Stroke.new(width: 0.8))
        badge_run = shape_draw(blk.badge, badge_size, blk.color, @ui_font)
        canvas.save do
          canvas.translate(bx + 6_f32, cy + 12.5_f32)
          canvas.draw(badge_run)
        end

        # Muted source tag (right-aligned on the header row).
        if src = blk.source
          sx = {px + popup_w - pad_x - blk.source_w, bx + blk.badge_w + 8_f32}.max
          src_run = shape_draw(src, source_size, @theme.gutter_active_foreground, @ui_font)
          canvas.save do
            canvas.translate(sx, cy + 12.5_f32)
            canvas.draw(src_run)
          end
        end

        # Cleanly wrapped message lines in high-contrast foreground text.
        my = cy + badge_h + 5_f32
        blk.wrapped_lines.each do |line|
          run = shape_draw(line, body_size, @theme.foreground, @ui_font)
          canvas.save do
            canvas.translate(bx, my + 12.5_f32)
            canvas.draw(run)
          end
          my += body_row_h
        end

        cy += blk.height
        if idx + 1 < blocks.size
          fill_rect(canvas, px + pad_x, cy + 6_f32, popup_w - pad_x * 2, 1_f32, @theme.gutter_border)
          cy += 13_f32
        end
      end

      # Optional LSP hover documentation below diagnostics.
      unless doc_lines.empty?
        unless blocks.empty?
          fill_rect(canvas, px + pad_x, cy + 6_f32, popup_w - pad_x * 2, 1_f32, @theme.gutter_border)
          cy += 13_f32
        end
        doc_lines.each do |dl|
          if dl.text.empty?
            cy += 8_f32
            next
          end
          if dl.code
            code_bg = Garnet::Vector::Path.round_rect(px + pad_x, cy - 1_f32, popup_w - pad_x * 2, body_row_h, 3_f32)
            canvas.fill(code_bg, @theme.gutter_background)
            run = shape_draw(dl.text, 11.5_f32, @theme.foreground, @font)
            canvas.save do
              canvas.translate(px + pad_x + 6_f32, cy + 12_f32)
              canvas.draw(run)
            end
          else
            run = shape_draw(dl.text, body_size, @theme.foreground, @ui_font)
            canvas.save do
              canvas.translate(px + pad_x, cy + 12.5_f32)
              canvas.draw(run)
            end
          end
          cy += body_row_h
        end
      end
    end

    private def severity_badge_label(severity : LSP::Severity) : String
      case severity
      in .error?       then "ERROR"
      in .warning?     then "WARN"
      in .information? then "INFO"
      in .hint?        then "HINT"
      end
    end

    private def measure_text_family(text : String, size : Float32, family : Garnet::Text::FontFamily) : Float32
      return 0_f32 if text.empty?
      family.font_for(text).shape(text, size).advance_x.to_f32
    end

    private def wrap_hover_text(text : String, max_w : Float32, size : Float32,
                                family : Garnet::Text::FontFamily, *, max_lines : Int32 = 8) : Array(String)
      lines = [] of String
      text.each_line do |raw_para|
        para = raw_para.rstrip
        break if lines.size >= max_lines
        if para.empty?
          next
        end
        if measure_text_family(para, size, family) <= max_w
          lines << para
          next
        end
        current = ""
        para.split(' ').each do |word|
          break if lines.size >= max_lines
          candidate = current.empty? ? word : "#{current} #{word}"
          if measure_text_family(candidate, size, family) <= max_w
            current = candidate
          elsif current.empty?
            # Single token wider than max_w: truncate cleanly with ellipsis.
            lines << truncate_to_width(word, max_w, size, family)
          else
            lines << current
            current = word
          end
        end
        if !current.empty? && lines.size < max_lines
          lines << (measure_text_family(current, size, family) <= max_w ? current : truncate_to_width(current, max_w, size, family))
        end
      end
      lines
    end

    private def truncate_to_width(text : String, max_w : Float32, size : Float32, family : Garnet::Text::FontFamily) : String
      return text if text.empty? || measure_text_family(text, size, family) <= max_w
      chars = text.chars
      lo = 0
      hi = chars.size
      while lo < hi
        mid = (lo + hi + 1) // 2
        candidate = "#{text[0, mid]}…"
        if measure_text_family(candidate, size, family) <= max_w
          lo = mid
        else
          hi = mid - 1
        end
      end
      lo > 0 ? "#{text[0, lo]}…" : "…"
    end

    private def completion_popup_width(items : Array(CompletionItem), viewport_w : Float32) : Float32
      needed = 270_f32
      items.each do |item|
        label_w = @font.font_for(item.label).shape(item.label, 12.5_f32).advance_x.to_f32
        det_w = item.detail.empty? ? 0_f32 : measure_ui(item.detail, 11_f32) + 16_f32
        row_w = 56_f32 + label_w + det_w + 12_f32
        needed = row_w if row_w > needed
      end
      needed.clamp(270_f32, {viewport_w - @gutter_width - 16_f32, 270_f32}.max).clamp(270_f32, 420_f32)
    end

    private def measure_ui(text : String, size : Float32) : Float32
      @ui_font.font_for(text).shape(text, size).advance_x.to_f32
    end

    private def paint_completion_popup(canvas : G::Recorder, caret_x : Float32, caret_y : Float32, w : Float32, h : Float32) : Nil
      items = @completion_items
      return if items.empty?
      row_h = 22_f32
      popup_w = completion_popup_width(items, w)
      visible_rows = {items.size, 10}.min
      popup_h = visible_rows * row_h + 8_f32

      px = caret_x.clamp(@gutter_width + 4_f32, {w - popup_w - 10_f32, @gutter_width + 4_f32}.max)
      py = caret_y + @line_height + 2_f32
      if py + popup_h > h - 4_f32 && caret_y - popup_h - 2_f32 >= 4_f32
        py = caret_y - popup_h - 2_f32
      end
      @popup_rect = PopupRect.new(px, py, popup_w, popup_h, row_h)

      # Border + background
      fill_rect(canvas, px - 1_f32, py - 1_f32, popup_w + 2_f32, popup_h + 2_f32, @theme.popup_border)
      fill_rect(canvas, px, py, popup_w, popup_h, @theme.popup_background)

      start_idx = @completion_index >= visible_rows ? @completion_index - visible_rows + 1 : 0
      visible_rows.times do |i|
        idx = start_idx + i
        break if idx >= items.size
        item = items[idx]
        ry = py + 4_f32 + i * row_h
        if idx == @completion_index
          fill_rect(canvas, px + 3_f32, ry, popup_w - 6_f32, row_h, @theme.popup_selected)
        end

        # Kind badge
        badge_color = @theme.badge_color(item.kind)
        badge_run = shape_draw(item.kind, 11_f32, badge_color, @font)
        canvas.save do
          canvas.translate(px + 8_f32, ry + 15_f32)
          canvas.draw(badge_run)
        end

        # Completion label
        label_color = idx == @completion_index ? Garnet::Color::WHITE : @theme.foreground
        label_run = shape_draw(item.label, 12.5_f32, label_color, @font)
        canvas.save do
          canvas.translate(px + 48_f32, ry + 15_f32)
          canvas.draw(label_run)
        end

        # Detail tag on right
        unless item.detail.empty?
          det_run = shape_draw(item.detail, 11_f32, @theme.popup_detail, @ui_font)
          det_w = @ui_font.font_for(item.detail).shape(item.detail, 11_f32).advance_x.to_f32
          dx = px + popup_w - 10_f32 - det_w
          if dx > px + 140_f32
            canvas.save do
              canvas.translate(dx, ry + 15_f32)
              canvas.draw(det_run)
            end
          end
        end
      end
    end

    private def render_line_cached(row : Int32, line_str : String, sb : Int32, eb : Int32,
                                   spans : Array(TreeSitter::HighlightSpan)) : CachedLine
      h = 14695981039346656037_u64
      spans.each do |s|
        cs = {s.start_byte, sb}.max
        ce = {s.end_byte, eb}.min
        next if ce <= cs
        h = (h ^ (cs - sb).to_u64) &* 1099511628211_u64
        h = (h ^ (ce - sb).to_u64) &* 1099511628211_u64
        h = (h ^ s.capture.hash.to_u64) &* 1099511628211_u64
      end

      if cached = @line_cache[row]?
        return cached if cached.text == line_str && cached.spans_hash == h
      end

      @line_cache.clear if @line_cache.size > 256

      x = 0_f32
      drawing = G::Drawing.record do |rec|
        pos = sb
        spans.each do |s|
          cs = {s.start_byte, pos}.max
          ce = {s.end_byte, eb}.min
          next if ce <= cs
          if cs > pos
            seg = slice_expanded(line_str, pos - sb, cs - sb)
            x = draw_segment(rec, seg, x, @theme.foreground)
          end
          seg = slice_expanded(line_str, cs - sb, ce - sb)
          x = draw_segment(rec, seg, x, @theme.color_for(s.capture))
          pos = ce
        end
        if pos < eb
          seg = slice_expanded(line_str, pos - sb, eb - sb)
          x = draw_segment(rec, seg, x, @theme.foreground)
        end
      end

      entry = CachedLine.new(line_str, h, drawing, x)
      @line_cache[row] = entry
      entry
    end

    private def slice_expanded(line_str : String, rel_start : Int32, rel_end : Int32) : String
      s = {rel_start, 0}.max
      e = {rel_end, line_str.bytesize}.min
      return "" if e <= s || s >= line_str.bytesize
      raw = line_str.byte_slice(s, e - s)
      raw.includes?('\t') ? raw.gsub('\t', "  ") : raw
    end

    private def draw_segment(rec : G::Recorder, seg : String, x : Float32, color : Garnet::Color) : Float32
      return x if seg.empty?
      font = @font.font_for(seg)
      run = font.shape(seg, @font_size)
      rec.save do
        rec.translate(x, @ascent + 2_f32)
        rec.draw(run.primitive(color))
      end
      x + run.advance_x.to_f32
    end

    private def shape_draw(text : String, size : Float32, color : Garnet::Color, family : Garnet::Text::FontFamily) : G::Drawing
      font = family.font_for(text)
      run = font.shape(text, size)
      G::Drawing.record { |r| r.draw(run.primitive(color)) }
    end

    private def has_gutter_markers?(buf : CodeBuffer) : Bool
      return true if @diagnostics_enabled && @show_diagnostic_markers && !@diagnostics.empty?
      return true unless @execution_line.nil?
      if (path = buf.path) && (store = @breakpoints)
        return true unless store.lines(path).empty?
      end
      false
    end

    private def gutter_entry(num : Int32, active : Bool) : Tuple(G::Drawing, Float32)
      key = {num, active}
      if cached = @gutter_cache[key]?
        return cached
      end
      @gutter_cache.clear if @gutter_cache.size > 512
      color = active ? @theme.gutter_active_foreground : @theme.gutter_foreground
      str = num.to_s
      font = @font.font_for(str)
      run = font.shape(str, @font_size * 0.9_f32)
      drawing = G::Drawing.record do |rec|
        rec.translate(0_f32, @ascent + 2_f32)
        rec.draw(run.primitive(color))
      end
      entry = {drawing, run.advance_x.to_f32}
      @gutter_cache[key] = entry
      entry
    end

    private def fill_rect(canvas : G::Recorder, x : Float32, y : Float32, w : Float32, h : Float32, color : Garnet::Color) : Nil
      return if w <= 0_f32 || h <= 0_f32
      canvas.save do
        canvas.translate(x, y)
        canvas.scale(w, h)
        canvas.draw_mesh(G::Drawing::QUAD, G::Material.new(G::TextureRegion.new(G::Drawing.white), tint: color))
      end
    end

    # Problem counts plus the first diagnostic on the cursor's line.
    private def diagnostic_status(row : Int32) : String
      return "" unless @diagnostics_enabled
      return "" if @diagnostics.empty?
      errors = @diagnostics.count(&.severity.error?)
      warnings = @diagnostics.count(&.severity.warning?)
      text = "   |   #{errors} errors, #{warnings} warnings"
      if diag = @diagnostics.find { |item| item.line == row }
        text += "   |   #{diagnostic_label(diag)}"
      end
      text
    end

    # The status bar text (for hosts and specs).
    def status_text : String
      @status_text
    end

    private def rebuild_status : Nil
      text = if buf = @buffer
               row, col = buf.cursor_line_col
               mod = buf.dirty? ? "  •  Modified" : ""
               "#{buf.language_name}   |   Ln #{row + 1}, Col #{col + 1}   |   #{buf.line_count} lines   |   UTF-8   |   2 spaces#{mod}#{diagnostic_status(row)}"
             else
               "No file open"
             end
      return if text == @status_text
      @status_text = text
      @status_left.children.to_a.each &.kill!
      lbl = U::Widgets.label(U::Label.new(text, @ui_font, 11.5_f32, @theme.gutter_active_foreground),
        U::Style.new(layout: L::Style.new(grow: 1_f32, min_width: 0_f32, basis: 0_f32), clip: true))
      @status_left << lbl
    end
  end
end
