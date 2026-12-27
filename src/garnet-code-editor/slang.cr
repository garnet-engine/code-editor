module Garnet::CodeEditor
  # Slang shares C-style syntax with GLSL. Use the bundled incremental
  # grammar for editing, and leave type checking and resolution to slangd.
  module Slang
    KEYWORDS = %w[import module export public private internal namespace extension interface associatedtype
      typealias let var func struct class enum generic where this static const uniform groupshared in out
      inout ref if else for while do switch case default break continue discard return true false]
    TYPES = %w[void bool bool2 bool3 bool4 int int2 int3 int4 uint uint2 uint3 uint4 float float2 float3 float4
      float2x2 float3x3 float4x4 half half2 half3 half4 double vector matrix Texture1D Texture2D Texture2DArray
      Texture3D TextureCube RWTexture2D SamplerState SamplerComparisonState ConstantBuffer ParameterBlock
      StructuredBuffer RWStructuredBuffer ByteAddressBuffer RWByteAddressBuffer]
    FUNCTIONS = %w[abs acos all any asin atan atan2 ceil clamp cos cross ddx ddy distance dot exp floor
      fmod frac fwidth isfinite length lerp log max min mul normalize pow reflect refract round rsqrt saturate
      sin smoothstep sqrt step tan transpose]
    SEMANTICS = %w[SV_Position SV_Target SV_Depth SV_VertexID SV_InstanceID SV_DispatchThreadID SV_IsFrontFace]

    HIGHLIGHTS = TreeSitter::BuiltinQueries::GLSL_HIGHLIGHTS + "\n" + <<-QUERY
      ([(identifier) (type_identifier)] @keyword (#match? @keyword "^(#{KEYWORDS.join("|")})$"))
      ([(identifier) (type_identifier)] @type (#match? @type "^(#{TYPES.join("|")})$"))
      ([(identifier) (type_identifier)] @constant.builtin (#match? @constant.builtin "^SV_"))
      QUERY

    class_getter language : TreeSitter::LanguageDefinition do
      TreeSitter::LanguageDefinition.new("slang", "Slang", [".slang"], TreeSitter::Language.glsl, HIGHLIGHTS)
    end

    # Keep local completions useful on machines without the SDK and during
    # server startup. Skip comments and literal contents, including incomplete ones.
    private DECLARATION = %r{//[^\n]*|/\*.*?(?:\*/|\z)|"(?:\\.|[^"\\])*(?:"|\z)|\b(\w+)(?:<[^;{}\n]+>)?\s+(\w+)\s*(?=([(;=,:\[){}]))}m

    def self.candidates(source : String, & : CompletionItem ->) : Nil
      source.scan(DECLARATION) do |match|
        type = match[1]? || next
        next if type.in?("return", "import", "module", "if", "else", "while", "case")
        kind = if type.in?("struct", "class", "interface", "enum", "typealias")
                 "type"
               elsif match[3] == "("
                 "fn"
               else
                 "var"
               end
        yield CompletionItem.new(match[2], kind, type)
      end
      TYPES.each { |name| yield CompletionItem.new(name, "type", "Slang") }
      KEYWORDS.each { |name| yield CompletionItem.new(name, "kw", "Slang") }
      FUNCTIONS.each { |name| yield CompletionItem.new(name, "fn", "Slang") }
      SEMANTICS.each { |name| yield CompletionItem.new(name, "var", "Slang") }
    end
  end
end
