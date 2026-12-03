require "json"
require "uri"

module Garnet::CodeEditor::LSP
  # How a server counts `Position#character`: UTF-16 code units (the LSP
  # default) or UTF-8 bytes, negotiated through `positionEncoding`.
  enum PositionEncoding
    Utf16
    Utf8
  end

  # A zero-based line and character offset.
  record Position, line : Int32, character : Int32 do
    def self.from_json(any : JSON::Any?) : Position?
      return unless any
      line = RPC.get(any, "line").try(&.as_i?)
      char = RPC.get(any, "character").try(&.as_i?)
      return unless line && char
      new(line, char)
    end

    def to_json(json : JSON::Builder) : Nil
      json.object do
        json.field "line", @line
        json.field "character", @character
      end
    end
  end

  # A half-open range between two positions.
  record TextRange, start : Position, finish : Position do
    def self.from_json(any : JSON::Any?) : TextRange?
      return unless any
      start = Position.from_json(RPC.get(any, "start"))
      finish = Position.from_json(RPC.get(any, "end"))
      return unless start && finish
      new(start, finish)
    end

    def to_json(json : JSON::Builder) : Nil
      json.object do
        json.field "start", @start
        json.field "end", @finish
      end
    end
  end

  # Diagnostic severity, numbered as in the protocol.
  enum Severity
    Error       = 1
    Warning     = 2
    Information = 3
    Hint        = 4
  end

  # One problem a server reported for a document.
  record Diagnostic, range : TextRange, severity : Severity, message : String,
    source : String? = nil, code : String? = nil do
    def self.from_json(any : JSON::Any) : Diagnostic?
      range = TextRange.from_json(RPC.get(any, "range"))
      message = RPC.get(any, "message").try(&.as_s?)
      return unless range && message
      severity = RPC.get(any, "severity").try(&.as_i?).try { |value| Severity.from_value?(value) } || Severity::Error
      code = RPC.get(any, "code").try { |value| value.as_s? || value.as_i64?.try(&.to_s) }
      new(range, severity, message, RPC.get(any, "source").try(&.as_s?), code)
    end
  end

  # A position in a file, from definition requests.
  record Location, uri : String, range : TextRange do
    # The local path for `#uri`, or `nil` for non-file URIs.
    def path : String?
      LSP.path_for(@uri)
    end

    # Parses `Location`, `Location[]` and `LocationLink[]` results.
    def self.list_from_json(any : JSON::Any?) : Array(Location)
      return [] of Location unless any
      if items = any.as_a?
        items.compact_map { |item| from_json(item) }
      else
        from_json(any).try { |loc| [loc] } || [] of Location
      end
    end

    def self.from_json(any : JSON::Any) : Location?
      return unless any.as_h?
      if uri = RPC.get(any, "targetUri").try(&.as_s?)
        range = TextRange.from_json(RPC.get(any, "targetSelectionRange")) || TextRange.from_json(RPC.get(any, "targetRange"))
      else
        uri = RPC.get(any, "uri").try(&.as_s?)
        range = TextRange.from_json(RPC.get(any, "range"))
      end
      return unless uri && range
      new(uri, range)
    end
  end

  # A hover result flattened to display text.
  record Hover, text : String, range : TextRange? = nil do
    def self.from_json(any : JSON::Any?) : Hover?
      return unless any && any.as_h?
      text = LSP.flatten_markup(RPC.get(any, "contents")).strip
      return if text.empty?
      new(text, TextRange.from_json(RPC.get(any, "range")))
    end
  end

  # A completion candidate offered by a server.
  record CompletionEntry, label : String, kind : Int32? = nil, detail : String? = nil,
    insert_text : String? = nil, sort_text : String? = nil, filter_text : String? = nil do
    def self.list_from_json(any : JSON::Any?) : Array(CompletionEntry)
      return [] of CompletionEntry unless any
      items = any.as_a? || RPC.get(any, "items").try(&.as_a?) || [] of JSON::Any
      items.compact_map { |item| from_json(item) }
    end

    def self.from_json(any : JSON::Any) : CompletionEntry?
      label = RPC.get(any, "label").try(&.as_s?)
      return unless label
      text = RPC.get(any, "textEdit").try { |edit| RPC.get(edit, "newText").try(&.as_s?) } || RPC.get(any, "insertText").try(&.as_s?)
      new(label, RPC.get(any, "kind").try(&.as_i?), RPC.get(any, "detail").try(&.as_s?), text,
        RPC.get(any, "sortText").try(&.as_s?), RPC.get(any, "filterText").try(&.as_s?))
    end

    # Converts to the editor's popup item, mapping the protocol's
    # `CompletionItemKind` onto the popup's badges.
    def to_item : CompletionItem
      CompletionItem.new(@label, badge, @detail || "lsp", @insert_text)
    end

    private def badge : String
      case @kind
      when 2, 3, 4          then "fn"    # Method, Function, Constructor
      when 5, 10            then "prop"  # Field, Property
      when 6, 18            then "var"   # Variable, Reference
      when 7, 8, 13, 22, 25 then "type"  # Class, Interface, Enum, Struct, TypeParameter
      when 9                then "mod"   # Module
      when 14               then "kw"    # Keyword
      when 12, 20, 21       then "const" # Value, EnumMember, Constant
      else                       "var"
      end
    end
  end

  # A `window/logMessage` or `window/showMessage` notification.
  record LogMessage, type : Int32, message : String, shown : Bool

  # Returns the `file://` URI for *path*.
  def self.uri_for(path : String) : String
    {% if flag?(:win32) %}
      windows_uri_for(File.expand_path(path))
    {% else %}
      "file://#{URI.encode_path(File.expand_path(path))}"
    {% end %}
  end

  # Returns the local path of a `file://` *uri*, or `nil` for other schemes.
  def self.path_for(uri : String) : String?
    parsed = URI.parse(uri)
    return unless parsed.scheme == "file"
    {% if flag?(:win32) %}
      windows_path_for(parsed)
    {% else %}
      URI.decode(parsed.path)
    {% end %}
  rescue URI::Error
    nil
  end

  # The `file://` URI for an absolute Windows *path*, in the form language
  # servers expect: `C:\a b\x.cr` becomes `file:///C:/a%20b/x.cr` and the
  # UNC path `\\server\share\x.cr` becomes `file://server/share/x.cr`.
  # `.uri_for` uses this on Windows.
  def self.windows_uri_for(path : String) : String
    slashed = path.gsub('\\', '/')
    if slashed.starts_with?("//")
      host, _, rest = slashed.lchop("//").partition('/')
      return "file://#{host}/#{URI.encode_path(rest)}"
    end
    if drive = slashed.match(/\A([A-Za-z]):/)
      return "file:///#{drive[1].upcase}:#{URI.encode_path(slashed[2..])}"
    end
    "file://#{URI.encode_path(slashed)}"
  end

  # The Windows path for a parsed `file://` *uri*: `file:///c%3A/x.cr` and
  # `file:///C:/x.cr` give `C:\x.cr` (drive letters upper-cased, as
  # `File.expand_path` usually reports them) and `file://server/share/x.cr`
  # gives `\\server\share\x.cr`. Paths without a drive or host are
  # returned decoded but otherwise unchanged. `.path_for` uses this on
  # Windows.
  def self.windows_path_for(uri : URI) : String
    path = URI.decode(uri.path)
    host = uri.host
    if host && !host.empty? && host != "localhost"
      "\\\\#{host}#{path.gsub('/', '\\')}"
    elsif drive = path.match(/\A\/([A-Za-z]):/)
      "#{drive[1].upcase}:#{path[3..].gsub('/', '\\')}"
    else
      path
    end
  end

  # Flattens `MarkedString`, `MarkedString[]` and `MarkupContent` into plain
  # text, dropping Markdown code fences.
  def self.flatten_markup(any : JSON::Any?) : String
    return "" unless any
    raw = if str = any.as_s?
            str
          elsif list = any.as_a?
            list.map { |item| flatten_markup(item) }.reject(&.empty?).join("\n\n")
          else
            RPC.get(any, "value").try(&.as_s?) || ""
          end
    raw.lines.reject(&.strip.starts_with?("```")).join('\n')
  end

  # Converts between buffer byte offsets and protocol positions.
  module Positions
    # The protocol position for byte *offset* of *buffer*.
    def self.to_lsp(buffer : CodeBuffer, offset : Int32, encoding : PositionEncoding = PositionEncoding::Utf16) : Position
      offset = offset.clamp(0, buffer.text.bytesize)
      line = buffer.point_for_byte(offset).row
      start = buffer.line_start(line)
      prefix = buffer.text.byte_slice(start, offset - start)
      Position.new(line, encoding.utf8? ? prefix.bytesize : utf16_length(prefix))
    end

    # The byte offset in *buffer* for *position*, clamped to the document.
    def self.to_byte(buffer : CodeBuffer, position : Position, encoding : PositionEncoding = PositionEncoding::Utf16) : Int32
      return 0 if position.line < 0
      return buffer.text.bytesize if position.line >= buffer.line_count
      start = buffer.line_start(position.line)
      line = buffer.line_text(position.line)
      start + byte_in_line(line, position.character, encoding)
    end

    # Number of UTF-16 code units in *text*.
    def self.utf16_length(text : String) : Int32
      text.each_char.sum { |char| char.ord >= 0x10000 ? 2 : 1 }
    end

    private def self.byte_in_line(line : String, character : Int32, encoding : PositionEncoding) : Int32
      return 0 if character <= 0
      if encoding.utf8?
        offset = {character, line.bytesize}.min
        while offset > 0 && offset < line.bytesize && (line.byte_at(offset) & 0xC0) == 0x80
          offset -= 1
        end
        return offset
      end
      units = 0
      bytes = 0
      line.each_char do |char|
        break if units >= character
        units += char.ord >= 0x10000 ? 2 : 1
        bytes += char.bytesize
      end
      bytes
    end
  end
end
