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

    getter entity : Entity
    getter editor_surface : Entity
    getter buffer : CodeBuffer?
    getter theme : SyntaxTheme
    getter autocomplete : AutocompleteEngine
    getter completion_items = [] of CompletionItem
    getter completion_index = 0
    getter scroll_y : Float32 = 0_f32
    getter scroll_x : Float32 = 0_f32

    property on_save : Proc(CodeBuffer, Nil)?
    property on_buffer_change : Proc(CodeBuffer, Nil)?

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
    @gutter_width : Float32 = 52_f32
    @marker_width : Float32 = 16_f32
    @text_pad_x : Float32 = 12_f32
    @text_pad_y : Float32 = 8_f32

    @viewport_w : Float32 = 800_f32
    @viewport_h : Float32 = 500_f32
    @line_cache = {} of Int32 => CachedLine
    @gutter_cache = {} of Tuple(Int32, Bool) => G::Drawing
    @status_bar : Entity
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
        layout: L::Style.new(direction: :row, height: L::Length.points(24_f32),
          padding: 4_f32, gap: 12_f32, align: :center, shrink: 0_f32),
        clip: true, rounded_clip: false))
      @status_bar << U::BoxStyle.new(fill: @theme.status_background, top: U::Border.new(1_f32, @theme.gutter_border))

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
      if !value.empty? && !value.includes?('\n') && (ch = value[-1]; ch.alphanumeric? || ch == '_' || ch == '.' || ch == ':' || ch == '@')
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
      queue_remote_completion(buf, prefix_start, explicit, items) if remote_completion?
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
      x = @gutter_width + @text_pad_x - @scroll_x + x_for_byte(buf, row, offset)
      {x, @text_pad_y + row * @line_height - @scroll_y}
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
      lines = diagnostics_at(offset).map { |diag| diagnostic_label(diag) }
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
      dismiss_completion
      ensure_cursor_visible
      notify_change(buf)
      true
    end

    def ensure_cursor_visible : Nil
      buf = @buffer
      return unless buf
      row, _ = buf.cursor_line_col
      caret_top = @text_pad_y + row * @line_height
      caret_bottom = caret_top + @line_height
      view_h = {@viewport_h, @line_height * 2}.max

      if caret_top < @scroll_y + @text_pad_y
        @scroll_y = {caret_top - @text_pad_y, 0_f32}.max
      elsif caret_bottom > @scroll_y + view_h - @text_pad_y
        @scroll_y = {caret_bottom - view_h + @text_pad_y, 0_f32}.max
      end
      clamp_scroll

      caret_x = x_for_byte(buf, row, buf.cursor)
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
      row = ((ly + @scroll_y - @text_pad_y) / @line_height).floor.to_i
      return unless 0 <= row < buf.line_count
      offset = byte_at_point(buf, lx, ly)
      rel_x = lx - @gutter_width - @text_pad_x + @scroll_x
      return if rel_x > x_for_byte(buf, row, buf.line_end(row)) + @char_width
      word_start, word_end = buf.word_bounds_at(offset)
      return offset if word_end > word_start || !diagnostics_at(offset).empty?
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
      row = ((ly + @scroll_y - @text_pad_y) / @line_height).floor.to_i
      return unless 0 <= row < buf.line_count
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
      @scroll_x += dx
      clamp_scroll
      {@scroll_x - old_x, @scroll_y - old_y}
    end

    private def clamp_scroll : Nil
      buf = @buffer
      unless buf
        @scroll_y = 0_f32
        @scroll_x = 0_f32
        return
      end
      total_h = @text_pad_y * 2 + buf.line_count * @line_height + @line_height * 3
      max_y = {total_h - @viewport_h, 0_f32}.max
      @scroll_y = @scroll_y.clamp(0_f32, max_y)
      @scroll_x = {@scroll_x, 0_f32}.max
    end

    private def byte_at_point(buf : CodeBuffer, lx : Float32, ly : Float32) : Int32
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

      digits = {buf.line_count.to_s.size, 3}.max
      @gutter_width = (digits * @char_width + 24_f32 + @marker_width).ceil
      clamp_scroll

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

      # 2. Query Tree-Sitter highlights ONLY for the visible line range!
      spans = buf.highlights_for_lines(first_line, last_line)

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
      paint_diagnostic_underlines(canvas, buf, first_line, last_line, text_origin_x)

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
        num_str = num.to_s
        num_w = num_str.size * @char_width
        gx = @gutter_width - 12_f32 - num_w
        drawing = gutter_drawing(num, active)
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
      x1 = {x1, @gutter_width}.max
      return if x2 <= x1
      y = @text_pad_y + (row + 1) * @line_height - @scroll_y - 3_f32
      color = @theme.diagnostic_color(diag.severity)
      # A two-step zigzag reads as the familiar squiggle at small sizes.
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

    private def paint_gutter_markers(canvas : G::Recorder, buf : CodeBuffer, first_line : Int32, last_line : Int32) : Nil
      worst = {} of Int32 => LSP::Severity
      @diagnostics.each do |diag|
        next unless first_line <= diag.line <= last_line
        current = worst[diag.line]?
        worst[diag.line] = diag.severity if current.nil? || diag.severity.value < current.value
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

    private def paint_hover_popup(canvas : G::Recorder, buf : CodeBuffer, text_origin_x : Float32,
                                  w : Float32, h : Float32) : Nil
      lines = hover_lines
      offset = @hover_byte
      if lines.empty? || offset.nil?
        @hover_rect = nil
        return
      end
      size = 12_f32
      row_h = 18_f32
      widths = lines.map { |line| line.empty? ? 0_f32 : measure_ui(line, size) }
      popup_w = ({widths.max? || 0_f32, 120_f32}.max + 20_f32).clamp(120_f32, {w - @gutter_width - 8_f32, 120_f32}.max)
      popup_h = lines.size * row_h + 12_f32
      row = buf.point_for_byte(offset).row
      anchor_x = text_origin_x + x_for_byte(buf, row, offset)
      line_top = @text_pad_y + row * @line_height - @scroll_y
      px = anchor_x.clamp(@gutter_width + 4_f32, {w - popup_w - 6_f32, @gutter_width + 4_f32}.max)
      py = line_top - popup_h - 4_f32
      py = line_top + @line_height + 4_f32 if py < 4_f32
      @hover_rect = PopupRect.new(px, py, popup_w, popup_h, row_h)
      fill_rect(canvas, px - 1_f32, py - 1_f32, popup_w + 2_f32, popup_h + 2_f32, @theme.popup_border)
      fill_rect(canvas, px, py, popup_w, popup_h, @theme.popup_background)
      lines.each_with_index do |line, index|
        next if line.empty?
        run = shape_draw(line, size, line_severity_color(line), @ui_font)
        canvas.save do
          canvas.translate(px + 10_f32, py + 6_f32 + index * row_h + 13_f32)
          canvas.draw(run)
        end
      end
    end

    private def line_severity_color(line : String) : Garnet::Color
      LSP::Severity.each do |severity|
        return @theme.diagnostic_color(severity) if line.starts_with?("#{severity}: ")
      end
      @theme.foreground
    end

    private def measure_ui(text : String, size : Float32) : Float32
      @ui_font.font_for(text).shape(text, size).advance_x.to_f32
    end

    private def paint_completion_popup(canvas : G::Recorder, caret_x : Float32, caret_y : Float32, w : Float32, h : Float32) : Nil
      items = @completion_items
      return if items.empty?
      row_h = 22_f32
      popup_w = 270_f32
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

    private def gutter_drawing(num : Int32, active : Bool) : G::Drawing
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
      @gutter_cache[key] = drawing
      drawing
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
      @status_bar.children.to_a.each &.kill!
      lbl = U::Widgets.label(U::Label.new(text, @ui_font, 11.5_f32, @theme.gutter_active_foreground))
      @status_bar << lbl
    end
  end
end
