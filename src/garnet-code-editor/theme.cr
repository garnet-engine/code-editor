module Garnet::CodeEditor
  # Zed One Dark-inspired syntax and chrome palette for the code editor.
  class SyntaxTheme
    getter background : Garnet::Color
    getter gutter_background : Garnet::Color
    getter gutter_border : Garnet::Color
    getter gutter_foreground : Garnet::Color
    getter gutter_active_foreground : Garnet::Color
    getter active_line : Garnet::Color
    getter selection : Garnet::Color
    getter caret : Garnet::Color
    getter matching_bracket : Garnet::Color
    getter foreground : Garnet::Color
    getter scrollbar_track : Garnet::Color
    getter scrollbar_thumb : Garnet::Color
    getter popup_background : Garnet::Color
    getter popup_border : Garnet::Color
    getter popup_selected : Garnet::Color
    getter popup_detail : Garnet::Color
    getter status_background : Garnet::Color
    getter scopes : Hash(String, Garnet::Color)
    getter diagnostic_error : Garnet::Color
    getter diagnostic_warning : Garnet::Color
    getter diagnostic_info : Garnet::Color
    getter diagnostic_hint : Garnet::Color
    getter breakpoint : Garnet::Color
    getter execution_line : Garnet::Color
    getter execution_marker : Garnet::Color
    getter tab_accent : Garnet::Color
    getter sidebar_background : Garnet::Color
    getter sidebar_header : Garnet::Color
    getter sidebar_border : Garnet::Color

    def self.hex(rgb : UInt32, alpha : Float32 = 1_f32) : Garnet::Color
      r = ((rgb >> 16) & 0xFF) / 255.0
      g = ((rgb >> 8) & 0xFF) / 255.0
      b = (rgb & 0xFF) / 255.0
      Garnet::Color.srgb(r, g, b, alpha)
    end

    def initialize(
      @background = SyntaxTheme.hex(0x161920_u32),
      @gutter_background = SyntaxTheme.hex(0x13161C_u32),
      @gutter_border = SyntaxTheme.hex(0x252B37_u32),
      @gutter_foreground = SyntaxTheme.hex(0x525B6E_u32),
      @gutter_active_foreground = SyntaxTheme.hex(0xB8C2D6_u32),
      @active_line = SyntaxTheme.hex(0x1E232E_u32),
      @selection = SyntaxTheme.hex(0x2B5584_u32, 0.72_f32),
      @caret = SyntaxTheme.hex(0x61AFEF_u32),
      @matching_bracket = SyntaxTheme.hex(0x3D4960_u32, 0.85_f32),
      @foreground = SyntaxTheme.hex(0xDCE2EE_u32),
      @scrollbar_track = SyntaxTheme.hex(0x161920_u32, 0.0_f32),
      @scrollbar_thumb = SyntaxTheme.hex(0x475166_u32, 0.65_f32),
      @popup_background = SyntaxTheme.hex(0x1C212B_u32),
      @popup_border = SyntaxTheme.hex(0x364054_u32),
      @popup_selected = SyntaxTheme.hex(0x2B3B56_u32),
      @popup_detail = SyntaxTheme.hex(0x7B869C_u32),
      @status_background = SyntaxTheme.hex(0x13161C_u32),
      @scopes = SyntaxTheme.zed_one_dark_scopes,
      @diagnostic_error = SyntaxTheme.hex(0xE5534B_u32),
      @diagnostic_warning = SyntaxTheme.hex(0xD9A443_u32),
      @diagnostic_info = SyntaxTheme.hex(0x61AFEF_u32),
      @diagnostic_hint = SyntaxTheme.hex(0x7B869C_u32),
      @breakpoint = SyntaxTheme.hex(0xE5484D_u32),
      @execution_line = SyntaxTheme.hex(0x8A6D1F_u32, 0.38_f32),
      @execution_marker = SyntaxTheme.hex(0xF2C94C_u32),
      @tab_accent = SyntaxTheme.hex(0xF6B47C_u32),
      @sidebar_background = SyntaxTheme.hex(0x262A30_u32),
      @sidebar_header = SyntaxTheme.hex(0x1E2228_u32),
      @sidebar_border = SyntaxTheme.hex(0x3B424D_u32),
    )
    end

    def self.zed_one_dark : SyntaxTheme
      new
    end

    def self.zed_one_dark_scopes : Hash(String, Garnet::Color)
      {
        "keyword"               => hex(0xC678DD_u32),
        "preproc"               => hex(0xC678DD_u32),
        "type"                  => hex(0xE5C07B_u32),
        "type.builtin"          => hex(0xE5C07B_u32),
        "attribute"             => hex(0xE5C07B_u32),
        "function"              => hex(0x61AFEF_u32),
        "string"                => hex(0x98C379_u32),
        "string.special"        => hex(0x98C379_u32),
        "string.special.symbol" => hex(0x56B6C2_u32),
        "string.escape"         => hex(0x56B6C2_u32),
        "string.regex"          => hex(0x56B6C2_u32),
        "escape"                => hex(0x56B6C2_u32),
        "number"                => hex(0xD19A66_u32),
        "boolean"               => hex(0xD19A66_u32),
        "constant"              => hex(0xD19A66_u32),
        "constant.builtin"      => hex(0xD19A66_u32),
        "property"              => hex(0xE06C75_u32),
        "tag"                   => hex(0xE06C75_u32),
        "label"                 => hex(0xE06C75_u32),
        "variable"              => hex(0xDCE2EE_u32),
        "variable.special"      => hex(0xE5996D_u32),
        "variable.builtin"      => hex(0xE5996D_u32),
        "operator"              => hex(0x56B6C2_u32),
        "embedded"              => hex(0x56B6C2_u32),
        "comment"               => hex(0x6A7385_u32),
        "comment.doc"           => hex(0x8290A8_u32),
        "punctuation"           => hex(0x9DA6B8_u32),
        "punctuation.bracket"   => hex(0xABB2BF_u32),
        "punctuation.delimiter" => hex(0x8F98AA_u32),
        "punctuation.special"   => hex(0xC678DD_u32),
        "delimiter"             => hex(0x8F98AA_u32),
        "text.title"            => hex(0x61AFEF_u32),
        "text.strong"           => hex(0xE5C07B_u32),
        "text.emphasis"         => hex(0xC678DD_u32),
        "text.literal"          => hex(0x98C379_u32),
        "text.uri"              => hex(0x56B6C2_u32),
        "text.reference"        => hex(0xE06C75_u32),
        "markup.link"           => hex(0x56B6C2_u32),
        "none"                  => hex(0xDCE2EE_u32),
      }
    end

    # Resolves a tree-sitter capture name (e.g. "string.special.symbol") by
    # trying exact match then progressively shorter dotted prefixes, as Zed does.
    def color_for(capture : String) : Garnet::Color
      if c = @scopes[capture]?
        return c
      end
      key = capture
      while idx = key.rindex('.')
        key = key[0...idx]
        if c = @scopes[key]?
          return c
        end
      end
      @foreground
    end

    # The underline and marker color for a diagnostic *severity*.
    def diagnostic_color(severity : LSP::Severity) : Garnet::Color
      case severity
      in .error?       then @diagnostic_error
      in .warning?     then @diagnostic_warning
      in .information? then @diagnostic_info
      in .hint?        then @diagnostic_hint
      end
    end

    def badge_color(kind : String) : Garnet::Color
      case kind
      when "kw"    then color_for("keyword")
      when "fn"    then color_for("function")
      when "type"  then color_for("type")
      when "mod"   then color_for("type")
      when "prop"  then color_for("property")
      when "const" then color_for("constant")
      when "var"   then color_for("variable.special")
      when "shd"   then color_for("string")
      else              @popup_detail
      end
    end
  end
end
