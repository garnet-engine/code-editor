module Garnet::CodeEditor
  # Multi-line UTF-8 source code document with line indexing, undo/redo,
  # smart indentation, bracket matching, and incremental Tree-Sitter parsing.
  class CodeBuffer
    private record UndoEntry, text : String, anchor : Int32, cursor : Int32, timestamp : Time::Instant, coalescible : Bool
    private HISTORY_LIMIT         = 256
    private COALESCE_WINDOW       = 600.milliseconds
    private JSON_ASSET_EXTENSIONS = Set{".material", ".scene", ".prefab", ".anim", ".data"}

    getter text : String
    getter path : String?
    getter cursor : Int32 = 0
    getter anchor : Int32 = 0
    getter revision : UInt64 = 0_u64
    getter language : TreeSitter::LanguageDefinition?
    getter tree : TreeSitter::Tree?
    @line_starts : Array(Int32)
    @saved_text : String
    @parser : TreeSitter::Parser?
    @highlighter : TreeSitter::Highlighter?
    @undo = [] of UndoEntry
    @redo = [] of UndoEntry
    @preferred_col : Int32?

    def initialize(content : String = "", @path : String? = nil,
                   registry : TreeSitter::LanguageRegistry = TreeSitter::LanguageRegistry.default,
                   language_id : String? = nil)
      @text = normalize_newlines(content)
      @saved_text = @text
      @line_starts = compute_line_starts(@text)
      @language = if lid = language_id
                    registry[lid]? || (Slang.language if lid == "slang")
                  elsif p = @path
                    resolve_language(p, registry)
                  else
                    nil
                  end
      setup_tree_sitter
    end

    private def resolve_language(path : String, registry : TreeSitter::LanguageRegistry) : TreeSitter::LanguageDefinition?
      if lang = registry.for_path(path)
        return lang
      end
      return Slang.language if File.extname(path).downcase == ".slang"
      return registry["json"]? if JSON_ASSET_EXTENSIONS.includes?(File.extname(path).downcase)
      nil
    end

    def self.open(path : String, registry : TreeSitter::LanguageRegistry = TreeSitter::LanguageRegistry.default) : CodeBuffer
      content = File.exists?(path) ? File.read(path) : ""
      new(content, path: path, registry: registry)
    end

    def dirty? : Bool
      @text != @saved_text
    end

    def can_undo? : Bool
      !@undo.empty?
    end

    def can_redo? : Bool
      !@redo.empty?
    end

    def display_name : String
      if p = @path
        File.basename(p)
      else
        "untitled"
      end
    end

    def rebind_path(new_path : String,
                    registry : TreeSitter::LanguageRegistry = TreeSitter::LanguageRegistry.default) : Nil
      @path = new_path
      new_lang = resolve_language(new_path, registry)
      if new_lang.try(&.id) != @language.try(&.id)
        @language = new_lang
        @parser = nil
        @highlighter = nil
        @tree = nil
        setup_tree_sitter
      end
      @revision &+= 1
    end

    def language_name : String
      @language.try(&.display_name) || "Plain Text"
    end

    def line_count : Int32
      @line_starts.size
    end

    def line_start(line : Int32) : Int32
      @line_starts[line.clamp(0, @line_starts.size - 1)]
    end

    def line_end(line : Int32) : Int32
      idx = line.clamp(0, @line_starts.size - 1)
      if idx + 1 < @line_starts.size
        @line_starts[idx + 1] - 1
      else
        @text.bytesize
      end
    end

    def line_text(line : Int32) : String
      sb = line_start(line)
      eb = line_end(line)
      eb > sb ? @text.byte_slice(sb, eb - sb) : ""
    end

    def point_for_byte(byte_offset : Int32) : TreeSitter::Point
      b = byte_offset.clamp(0, @text.bytesize)
      next_line = @line_starts.bsearch_index { |start| start > b } || @line_starts.size
      row = {next_line - 1, 0}.max
      TreeSitter::Point.new(row, b - @line_starts[row])
    end

    def byte_for_line_col(line : Int32, char_col : Int32) : Int32
      sb = line_start(line)
      eb = line_end(line)
      return sb if char_col <= 0 || eb <= sb
      text = @text.byte_slice(sb, eb - sb)
      bytes = 0
      col = 0
      text.each_char do |ch|
        break if col >= char_col
        bytes += ch.bytesize
        col += 1
      end
      sb + bytes
    end

    def cursor_line_col : Tuple(Int32, Int32)
      pt = point_for_byte(@cursor)
      sb = @line_starts[pt.row]
      prefix = pt.column > 0 ? @text.byte_slice(sb, pt.column) : ""
      {pt.row, prefix.size}
    end

    def selection : Range(Int32, Int32)
      first, last = {@anchor, @cursor}.minmax
      first...last
    end

    def has_selection? : Bool
      @anchor != @cursor
    end

    def selected_text : String?
      r = selection
      return nil if r.begin == r.end
      @text.byte_slice(r.begin, r.end - r.begin)
    end

    def select(anchor : Int32, cursor : Int32) : Nil
      @anchor = clamp_char_boundary(anchor)
      @cursor = clamp_char_boundary(cursor)
      @preferred_col = nil
    end

    def set_cursor(byte_offset : Int32, extend_selection : Bool = false) : Nil
      pos = clamp_char_boundary(byte_offset)
      @cursor = pos
      @anchor = pos unless extend_selection
      @preferred_col = nil
    end

    def select_all : Nil
      @anchor = 0
      @cursor = @text.bytesize
      @preferred_col = nil
    end

    def select_word_at(byte_offset : Int32) : Nil
      first, last = word_bounds_at(byte_offset)
      @anchor = first
      @cursor = last
      @preferred_col = nil
    end

    def select_line(line : Int32) : Nil
      sb = line_start(line)
      eb = line + 1 < line_count ? line_start(line + 1) : @text.bytesize
      @anchor = sb
      @cursor = eb
      @preferred_col = nil
    end

    def word_bounds_at(byte_offset : Int32) : Tuple(Int32, Int32)
      pos = clamp_char_boundary(byte_offset)
      pt = point_for_byte(pos)
      sb = line_start(pt.row)
      eb = line_end(pt.row)
      return {pos, pos} if eb <= sb

      line = @text.byte_slice(sb, eb - sb)
      rel = pos - sb
      # Walk backwards to find start of identifier
      left = rel
      while left > 0
        prev_start = prev_char_offset(line, left)
        ch = line.byte_slice(prev_start, left - prev_start).char_at(0)
        break unless ident_char?(ch)
        left = prev_start
      end
      right = rel
      while right < line.bytesize
        next_end = next_char_offset(line, right)
        ch = line.byte_slice(right, next_end - right).char_at(0)
        break unless ident_char?(ch)
        right = next_end
      end
      {sb + left, sb + right}
    end

    def highlights_for_lines(first_line : Int32, last_line : Int32) : Array(TreeSitter::HighlightSpan)
      hl = @highlighter
      tr = @tree
      return [] of TreeSitter::HighlightSpan unless hl && tr
      f = first_line.clamp(0, line_count - 1)
      l = last_line.clamp(f, line_count - 1)
      sb = line_start(f)
      eb = line_end(l)
      return [] of TreeSitter::HighlightSpan if eb <= sb
      hl.highlight_range(tr, @text, sb, eb)
    end

    def save : Bool
      p = @path
      return false unless p
      File.write(p, @text)
      @saved_text = @text
      @revision += 1_u64
      true
    end

    def reload : Bool
      p = @path
      return false unless p && File.exists?(p)
      content = normalize_newlines(File.read(p))
      @text = content
      @saved_text = content
      @line_starts = compute_line_starts(@text)
      @cursor = @cursor.clamp(0, @text.bytesize)
      @anchor = @anchor.clamp(0, @text.bytesize)
      @undo.clear
      @redo.clear
      reparse_full
      @revision += 1_u64
      true
    end

    def insert(value : String) : Nil
      clean = normalize_newlines(value)
      return if clean.empty?
      r = selection

      # Auto-skip matching closer when typing a single closing char directly ahead of it
      if r.begin == r.end && clean.size == 1 && @cursor < @text.bytesize
        ch = clean[0]
        if (ch == ')' || ch == ']' || ch == '}' || ch == '"') && @text.byte_at(@cursor) == ch.ord
          set_cursor(@cursor + 1)
          return
        end
      end

      # Auto-close paired delimiters when typing at EOL or before whitespace/closer
      if r.begin == r.end && clean.size == 1
        pair = case clean[0]
               when '(' then ")"
               when '[' then "]"
               when '{' then "}"
               when '"' then "\""
               else          nil
               end
        if pair && auto_close_allowed?
          replace(r, clean + pair, coalescible: false)
          @cursor -= pair.bytesize
          @anchor = @cursor
          return
        end
      end

      coalesce = r.begin == r.end && clean.size == 1 && clean != "\n" && clean != " "
      replace(r, clean, coalescible: coalesce)
    end

    def newline : Nil
      r = selection
      pt = point_for_byte(r.begin)
      line = line_text(pt.row)
      indent = leading_whitespace(line)
      before_cursor = line.byte_slice(0, {r.begin - line_start(pt.row), line.bytesize}.min)
      trimmed = before_cursor.strip
      extra = should_increase_indent?(trimmed) ? "  " : ""

      # If pressing Enter right between `{|}` or `(|)` or `[|]`, split nicely across lines
      after_char = r.end < @text.bytesize ? @text.byte_at(r.end).chr : nil
      before_char = !trimmed.empty? ? trimmed[-1] : nil
      if (before_char == '{' && after_char == '}') ||
         (before_char == '(' && after_char == ')') ||
         (before_char == '[' && after_char == ']')
        insertion = "\n#{indent}  \n#{indent}"
        replace(r, insertion, coalescible: false)
        target = r.begin + 1 + indent.bytesize + 2
        @cursor = @anchor = target
      else
        replace(r, "\n#{indent}#{extra}", coalescible: false)
      end
    end

    def backspace : Nil
      r = selection
      if r.begin != r.end
        replace(r, "", coalescible: false)
        return
      end
      return if @cursor == 0

      # Delete matching auto-closed empty pair like `(|)` or `""`
      if @cursor < @text.bytesize
        prev_b = @text.byte_at(@cursor - 1).chr
        next_b = @text.byte_at(@cursor).chr
        if (prev_b == '(' && next_b == ')') || (prev_b == '[' && next_b == ']') ||
           (prev_b == '{' && next_b == '}') || (prev_b == '"' && next_b == '"')
          replace((@cursor - 1)...(@cursor + 1), "", coalescible: false)
          return
        end
      end

      prev = prev_char_offset(@text, @cursor)
      replace(prev...@cursor, "", coalescible: true)
    end

    def delete_forward : Nil
      r = selection
      if r.begin != r.end
        replace(r, "", coalescible: false)
        return
      end
      return if @cursor >= @text.bytesize
      nxt = next_char_offset(@text, @cursor)
      replace(@cursor...nxt, "", coalescible: true)
    end

    def indent(outdent : Bool = false) : Nil
      r = selection
      if !outdent && r.begin == r.end
        replace(r, "  ", coalescible: false)
        return
      end

      start_line = point_for_byte(r.begin).row
      end_pt = point_for_byte(r.end)
      end_line = end_pt.row
      end_line -= 1 if end_line > start_line && end_pt.column == 0

      first_byte = line_start(start_line)
      last_byte = line_end(end_line)
      block = @text.byte_slice(first_byte, last_byte - first_byte)
      lines = block.split('\n')
      delta_first = 0
      new_lines = lines.map_with_index do |ln, idx|
        if outdent
          if ln.starts_with?("  ")
            delta_first = -2 if idx == 0
            ln[2..]
          elsif ln.starts_with?("\t") || ln.starts_with?(" ")
            delta_first = -1 if idx == 0
            ln[1..]
          else
            ln
          end
        else
          delta_first = 2 if idx == 0
          "  #{ln}"
        end
      end
      replacement = new_lines.join('\n')
      return if replacement == block
      old_anchor, old_cursor = @anchor, @cursor
      replace(first_byte...last_byte, replacement, coalescible: false)
      if old_anchor == old_cursor
        pos = (old_cursor + delta_first).clamp(first_byte, first_byte + replacement.bytesize)
        @anchor = @cursor = clamp_char_boundary(pos)
      else
        @anchor = first_byte
        @cursor = first_byte + replacement.bytesize
      end
    end

    def toggle_comment : Nil
      prefix = case @language.try(&.id)
               when "glsl", "slang", "json" then "//"
               else                              "#"
               end
      r = selection
      start_line = point_for_byte(r.begin).row
      end_pt = point_for_byte(r.end)
      end_line = end_pt.row
      end_line -= 1 if end_line > start_line && end_pt.column == 0

      first_byte = line_start(start_line)
      last_byte = line_end(end_line)
      block = @text.byte_slice(first_byte, last_byte - first_byte)
      lines = block.split('\n')
      non_empty = lines.reject(&.strip.empty?)
      all_commented = !non_empty.empty? && non_empty.all? { |ln| ln.lstrip.starts_with?(prefix) }

      new_lines = lines.map do |ln|
        if ln.strip.empty?
          ln
        elsif all_commented
          ws = leading_whitespace(ln)
          rest = ln[ws.size..]
          if rest.starts_with?("#{prefix} ")
            ws + rest[(prefix.size + 1)..]
          elsif rest.starts_with?(prefix)
            ws + rest[prefix.size..]
          else
            ln
          end
        else
          ws = leading_whitespace(ln)
          "#{ws}#{prefix} #{ln[ws.size..]}"
        end
      end
      replacement = new_lines.join('\n')
      replace(first_byte...last_byte, replacement, coalescible: false)
    end

    def duplicate_line : Nil
      pt = point_for_byte(@cursor)
      ln = line_text(pt.row)
      eb = line_end(pt.row)
      replace(eb...eb, "\n#{ln}", coalescible: false)
      @cursor = @anchor = clamp_char_boundary(eb + 1 + pt.column)
    end

    def move_left(extend_selection : Bool = false) : Nil
      if !extend_selection && has_selection?
        set_cursor(selection.begin)
      elsif @cursor > 0
        set_cursor(prev_char_offset(@text, @cursor), extend_selection)
      else
        set_cursor(0, extend_selection)
      end
    end

    def move_right(extend_selection : Bool = false) : Nil
      if !extend_selection && has_selection?
        set_cursor(selection.end)
      elsif @cursor < @text.bytesize
        set_cursor(next_char_offset(@text, @cursor), extend_selection)
      else
        set_cursor(@text.bytesize, extend_selection)
      end
    end

    def move_word_left(extend_selection : Bool = false) : Nil
      pos = @cursor
      return set_cursor(0, extend_selection) if pos <= 0
      # Skip whitespace/newlines backward
      while pos > 0
        prev = prev_char_offset(@text, pos)
        ch = @text.byte_slice(prev, pos - prev).char_at(0)
        break unless ch.whitespace?
        pos = prev
      end
      if pos > 0
        prev = prev_char_offset(@text, pos)
        first_ident = ident_char?(@text.byte_slice(prev, pos - prev).char_at(0))
        while pos > 0
          prev = prev_char_offset(@text, pos)
          ch = @text.byte_slice(prev, pos - prev).char_at(0)
          break if ch.whitespace? || ident_char?(ch) != first_ident
          pos = prev
        end
      end
      set_cursor(pos, extend_selection)
    end

    def move_word_right(extend_selection : Bool = false) : Nil
      pos = @cursor
      len = @text.bytesize
      return set_cursor(len, extend_selection) if pos >= len
      while pos < len
        nxt = next_char_offset(@text, pos)
        ch = @text.byte_slice(pos, nxt - pos).char_at(0)
        break unless ch.whitespace?
        pos = nxt
      end
      if pos < len
        nxt = next_char_offset(@text, pos)
        first_ident = ident_char?(@text.byte_slice(pos, nxt - pos).char_at(0))
        while pos < len
          nxt = next_char_offset(@text, pos)
          ch = @text.byte_slice(pos, nxt - pos).char_at(0)
          break if ch.whitespace? || ident_char?(ch) != first_ident
          pos = nxt
        end
      end
      set_cursor(pos, extend_selection)
    end

    def move_vertical(delta_lines : Int32, extend_selection : Bool = false) : Nil
      row, col = cursor_line_col
      target_col = @preferred_col || col
      target_row = (row + delta_lines).clamp(0, line_count - 1)
      pos = byte_for_line_col(target_row, target_col)
      @cursor = pos
      @anchor = pos unless extend_selection
      @preferred_col = target_col
    end

    def move_home(extend_selection : Bool = false) : Nil
      pt = point_for_byte(@cursor)
      sb = line_start(pt.row)
      ws_len = leading_whitespace(line_text(pt.row)).bytesize
      first_non_ws = sb + ws_len
      target = (@cursor == first_non_ws || ws_len == 0) ? sb : first_non_ws
      set_cursor(target, extend_selection)
    end

    def move_end(extend_selection : Bool = false) : Nil
      pt = point_for_byte(@cursor)
      set_cursor(line_end(pt.row), extend_selection)
    end

    def undo : Bool
      return false unless entry = @undo.pop?
      @redo << UndoEntry.new(@text, @anchor, @cursor, Time.instant, false)
      @text = entry.text
      @anchor = entry.anchor
      @cursor = entry.cursor
      @preferred_col = nil
      @line_starts = compute_line_starts(@text)
      reparse_full
      @revision += 1_u64
      true
    end

    def redo : Bool
      return false unless entry = @redo.pop?
      @undo << UndoEntry.new(@text, @anchor, @cursor, Time.instant, false)
      @text = entry.text
      @anchor = entry.anchor
      @cursor = entry.cursor
      @preferred_col = nil
      @line_starts = compute_line_starts(@text)
      reparse_full
      @revision += 1_u64
      true
    end

    # Returns `{open_byte, close_byte}` if cursor is adjacent to a matching bracket pair.
    def matching_bracket : Tuple(Int32, Int32)?
      candidates = [@cursor, @cursor - 1]
      candidates.each do |pos|
        next if pos < 0 || pos >= @text.bytesize
        ch = @text.byte_at(pos).chr
        case ch
        when '(', '[', '{'
          close_ch = ch == '(' ? ')' : (ch == '[' ? ']' : '}')
          if match = scan_bracket_forward(pos, ch, close_ch)
            return {pos, match}
          end
        when ')', ']', '}'
          open_ch = ch == ')' ? '(' : (ch == ']' ? '[' : '{')
          if match = scan_bracket_backward(pos, open_ch, ch)
            return {match, pos}
          end
        end
      end
      nil
    end

    # Replace the draft while retaining the selection at valid UTF-8 boundaries.
    def replace_contents(content : String) : Nil
      text = normalize_newlines(content)
      return if @text == text
      anchor, cursor = @anchor, @cursor
      replace(0...@text.bytesize, text)
      self.select(anchor, cursor)
    end

    def replace(range : Range(Int32, Int32), replacement : String, *, coalescible : Bool = false) : Nil
      sb = range.begin.clamp(0, @text.bytesize)
      eb = range.end.clamp(sb, @text.bytesize)
      return if sb == eb && replacement.empty?

      now = Time.instant
      can_coalesce = coalescible && !@undo.empty? && @undo.last.coalescible && (now - @undo.last.timestamp) < COALESCE_WINDOW
      unless can_coalesce
        @undo.shift if @undo.size >= HISTORY_LIMIT
        @undo << UndoEntry.new(@text, @anchor, @cursor, now, coalescible)
      else
        prev = @undo.pop
        @undo << UndoEntry.new(prev.text, prev.anchor, prev.cursor, now, true)
      end
      @redo.clear

      start_pt = point_for_byte(sb)
      old_end_pt = point_for_byte(eb)

      new_text = String.build(@text.bytesize - (eb - sb) + replacement.bytesize) do |io|
        io << @text.byte_slice(0, sb)
        io << replacement
        io << @text.byte_slice(eb, @text.bytesize - eb)
      end

      new_end_byte = sb + replacement.bytesize
      new_end_pt = advance_point(start_pt, replacement)

      @text = new_text
      @line_starts = compute_line_starts(@text)
      @cursor = @anchor = new_end_byte
      @preferred_col = nil
      @revision += 1_u64

      if (parser = @parser) && (old_tree = @tree)
        edit = TreeSitter::InputEdit.new(sb, eb, new_end_byte, start_pt, old_end_pt, new_end_pt)
        old_tree.edit(edit)
        @tree = parser.parse(@text, old_tree)
      elsif parser = @parser
        @tree = parser.parse(@text)
      end
    end

    private def setup_tree_sitter : Nil
      if lang = @language
        @parser = TreeSitter::Parser.new(lang.language)
        @highlighter = TreeSitter::Highlighter.new(lang)
        reparse_full
      end
    end

    private def reparse_full : Nil
      if parser = @parser
        @tree = parser.parse(@text)
      end
    end

    private def compute_line_starts(str : String) : Array(Int32)
      starts = [0]
      slice = str.to_slice
      slice.each_with_index do |b, i|
        starts << (i + 1) if b == 10_u8
      end
      starts
    end

    private def normalize_newlines(str : String) : String
      str.includes?('\r') ? str.gsub("\r\n", "\n").gsub('\r', '\n') : str
    end

    private def advance_point(start : TreeSitter::Point, text : String) : TreeSitter::Point
      row = start.row
      col = start.column
      text.to_slice.each do |b|
        if b == 10_u8
          row += 1
          col = 0
        else
          col += 1
        end
      end
      TreeSitter::Point.new(row, col)
    end

    private def clamp_char_boundary(offset : Int32) : Int32
      pos = offset.clamp(0, @text.bytesize)
      while pos > 0 && pos < @text.bytesize && (@text.byte_at(pos) & 0xC0_u8) == 0x80_u8
        pos -= 1
      end
      pos
    end

    private def prev_char_offset(str : String, offset : Int32) : Int32
      pos = offset - 1
      while pos > 0 && (str.byte_at(pos) & 0xC0_u8) == 0x80_u8
        pos -= 1
      end
      {pos, 0}.max
    end

    private def next_char_offset(str : String, offset : Int32) : Int32
      pos = offset + 1
      len = str.bytesize
      while pos < len && (str.byte_at(pos) & 0xC0_u8) == 0x80_u8
        pos += 1
      end
      {pos, len}.min
    end

    private def ident_char?(ch : Char) : Bool
      ch.alphanumeric? || ch == '_' || ch == '?' || ch == '!'
    end

    private def leading_whitespace(line : String) : String
      i = 0
      while i < line.bytesize && (line.byte_at(i) == 32_u8 || line.byte_at(i) == 9_u8)
        i += 1
      end
      i > 0 ? line.byte_slice(0, i) : ""
    end

    private def should_increase_indent?(trimmed : String) : Bool
      return false if trimmed.empty?
      return true if trimmed.ends_with?('{') || trimmed.ends_with?('[') || trimmed.ends_with?('(') ||
                     trimmed.ends_with?(" do") || trimmed == "do" || trimmed.matches?(/\bdo\s*\|[^|]*\|$/)
      trimmed.matches?(/^(?:(?:private|protected|abstract)\s+)?(?:class|struct|module|enum|lib|union|annotation|def|macro|if|elsif|else|unless|case|when|while|until|begin|rescue|ensure)\b/)
    end

    private def auto_close_allowed? : Bool
      return true if @cursor >= @text.bytesize
      nxt = @text.byte_at(@cursor).chr
      nxt.whitespace? || nxt == ')' || nxt == ']' || nxt == '}' || nxt == ',' || nxt == ';'
    end

    private def scan_bracket_forward(start : Int32, open_ch : Char, close_ch : Char) : Int32?
      depth = 0
      limit = {start + 8192, @text.bytesize}.min
      i = start
      while i < limit
        b = @text.byte_at(i).chr
        if b == open_ch
          depth += 1
        elsif b == close_ch
          depth -= 1
          return i if depth == 0
        end
        i += 1
      end
      nil
    end

    private def scan_bracket_backward(start : Int32, open_ch : Char, close_ch : Char) : Int32?
      depth = 0
      limit = {start - 8192, 0}.max
      i = start
      while i >= limit
        b = @text.byte_at(i).chr
        if b == close_ch
          depth += 1
        elsif b == open_ch
          depth -= 1
          return i if depth == 0
        end
        i -= 1
      end
      nil
    end
  end
end
