module Garnet::CodeEditor
  record CompletionItem, label : String, kind : String, detail : String = "",
    insert_text : String? = nil, builtin_shard : String? = nil do
    def replacement : String
      insert_text || label
    end
  end

  # Context-aware autocomplete engine powered by the live Tree-Sitter AST,
  # current buffer symbols, Crystal language keywords/stdlib, and a lazy
  # project `.cr` workspace symbol index.
  class AutocompleteEngine
    CRYSTAL_KEYWORDS = [
      "abstract", "alias", "annotation", "as", "as?", "begin", "break", "case",
      "class", "def", "do", "else", "elsif", "end", "ensure", "enum", "extend",
      "false", "fun", "getter", "getter?", "if", "in", "include", "is_a?", "lib",
      "macro", "module", "next", "nil", "nil?", "of", "out", "pointerof",
      "previous_def", "private", "property", "property?", "protected", "record",
      "require", "rescue", "responds_to?", "return", "select", "self", "setter",
      "sizeof", "spawn", "struct", "super", "then", "true", "type", "typeof",
      "uninitialized", "union", "unless", "until", "when", "while", "with", "yield",
    ]

    CRYSTAL_TYPES = [
      "Array", "Bool", "Bytes", "Char", "Color", "Dir", "Entity", "Exception",
      "File", "Float32", "Float64", "Hash", "Int16", "Int32", "Int64", "Int8",
      "IO", "JSON", "Mat4", "Math", "NamedTuple", "Nil", "Path", "Pointer",
      "Proc", "Random", "Range", "Regex", "Set", "Slice", "StaticArray",
      "String", "Symbol", "Thread", "Time", "Tuple", "UInt16", "UInt32",
      "UInt64", "UInt8", "Vec2", "Vec3", "Vec4", "World",
    ]

    CRYSTAL_METHODS = [
      "all?", "any?", "as", "as?", "bytesize", "chars", "clamp", "clear",
      "compact", "compact_map", "delete", "dup", "each", "each_char",
      "each_with_index", "empty?", "ends_with?", "find", "first", "first?",
      "flat_map", "gsub", "includes?", "index", "is_a?", "join", "keys", "last",
      "last?", "lines", "lstrip", "map", "matches?", "max", "min", "nil?",
      "none?", "not_nil!", "pop", "pop?", "push", "reject", "replace",
      "reverse_each", "round", "rstrip", "select", "shift", "size", "sort",
      "sort_by", "split", "starts_with?", "strip", "sub", "sum", "to_a",
      "to_f32", "to_f64", "to_h", "to_i", "to_i32", "to_s", "to_set", "try",
      "uniq", "values",
    ]

    GLSL_KEYWORDS = [
      "attribute", "break", "buffer", "case", "centroid", "coherent", "const",
      "continue", "default", "discard", "do", "else", "flat", "for", "highp",
      "if", "in", "inout", "invariant", "layout", "lowp", "mediump",
      "noperspective", "out", "patch", "precise", "precision", "readonly",
      "return", "sample", "shared", "smooth", "struct", "subroutine", "switch",
      "uniform", "varying", "while", "writeonly",
    ]

    GLSL_TYPES = [
      "bool", "bvec2", "bvec3", "bvec4", "double", "dvec2", "dvec3", "dvec4",
      "float", "int", "isampler2D", "ivec2", "ivec3", "ivec4", "mat2", "mat3",
      "mat4", "sampler2D", "sampler2DArray", "sampler2DShadow", "sampler3D",
      "samplerCube", "uint", "usampler2D", "uvec2", "uvec3", "uvec4", "vec2",
      "vec3", "vec4", "void",
    ]

    GLSL_BUILTINS = [
      "abs", "acos", "asin", "atan", "ceil", "clamp", "cos", "cross", "dFdx",
      "dFdy", "degrees", "distance", "dot", "exp", "exp2", "faceforward",
      "floor", "fract", "fwidth", "gl_FragCoord", "gl_FragDepth",
      "gl_FrontFacing", "gl_InstanceID", "gl_Position", "gl_VertexID",
      "inversesqrt", "length", "log", "log2", "max", "min", "mix", "mod",
      "normalize", "pow", "radians", "reflect", "refract", "round", "sign",
      "sin", "smoothstep", "sqrt", "step", "tan", "texelFetch", "texture",
      "textureGrad", "textureLod", "textureSize",
    ]

    getter workspace_root : String?
    property builtin_shards : Hash(String, String) = ShardDependencies::BUILTIN_SHARDS
    @workspace_types = [] of CompletionItem
    @workspace_methods = [] of CompletionItem
    @workspace_indexed = false

    def initialize(@workspace_root : String? = nil,
                   @builtin_shards : Hash(String, String) = ShardDependencies::BUILTIN_SHARDS)
    end

    def workspace_root=(root : String?) : Nil
      return if @workspace_root == root
      @workspace_root = root
      @workspace_indexed = false
      @workspace_types.clear
      @workspace_methods.clear
    end

    def reindex_workspace : Nil
      @workspace_indexed = false
      ensure_workspace_index
    end

    # Returns `{prefix_start_byte, items}` for the current cursor position.
    # When *explicit* is false (auto-trigger while typing), suppresses results
    # inside comments/strings or when fewer than 2 identifier characters are typed
    # (unless immediately after `.`, `::`, or `@`).
    def complete(buffer : CodeBuffer, *, explicit : Bool = false, limit : Int32 = 12) : Tuple(Int32, Array(CompletionItem))
      cursor = buffer.cursor
      return {cursor, [] of CompletionItem} if cursor < 0 || cursor > buffer.text.bytesize

      lang_id = buffer.language.try(&.id)
      # Avoid intrusive popups while writing Markdown prose unless explicitly requested
      if !explicit && lang_id == "markdown"
        return {cursor, [] of CompletionItem}
      end

      # Inside a Crystal `require "..."` statement, complete shard names from
      # `shard.yml`, `garnet.project.json`, and built-in framework shards.
      if (lang_id.nil? || lang_id == "crystal") && (req = require_shard_context(buffer, cursor))
        req_start, req_prefix = req
        return {req_start, score_and_filter(gather_shard_candidates, req_prefix, limit)}
      end

      # Suppress auto-trigger inside comments or string literals via Tree-Sitter AST
      if !explicit && inside_comment_or_string?(buffer, cursor)
        return {cursor, [] of CompletionItem}
      end

      pt = buffer.point_for_byte(cursor)
      sb = buffer.line_start(pt.row)
      line_prefix = cursor > sb ? buffer.text.byte_slice(sb, cursor - sb) : ""

      # Extract active identifier prefix and trigger operator (`.`, `::`, `@`)
      prefix_start = cursor
      while prefix_start > sb
        prev = prefix_start - 1
        ch = buffer.text.byte_at(prev).chr
        break unless ch.alphanumeric? || ch == '_' || ch == '?' || ch == '!'
        prefix_start = prev
      end
      prefix = cursor > prefix_start ? buffer.text.byte_slice(prefix_start, cursor - prefix_start) : ""

      trigger = :general
      if prefix_start >= sb + 2 && buffer.text.byte_slice(prefix_start - 2, 2) == "::"
        trigger = :namespace
      elsif prefix_start >= sb + 1 && buffer.text.byte_at(prefix_start - 1) == '.'.ord
        trigger = :member
      elsif prefix_start >= sb + 1 && buffer.text.byte_at(prefix_start - 1) == '@'.ord
        trigger = :ivar
        prefix_start -= 1
        prefix = "@#{prefix}"
      end

      if !explicit
        if trigger == :general && prefix.size < 2
          return {prefix_start, [] of CompletionItem}
        end
        if trigger == :ivar && prefix.size < 2
          return {prefix_start, [] of CompletionItem}
        end
      end

      ensure_workspace_index if lang_id.nil? || lang_id == "crystal"
      candidates = gather_candidates(buffer, trigger)
      scored = score_and_filter(candidates, prefix, limit)
      {prefix_start, scored}
    end

    # Merges *remote* items (from a language server) with *local* ones,
    # dropping duplicate labels (the remote item wins), and ranks them
    # against *prefix* as `#complete` does.
    def merge(local : Array(CompletionItem), remote : Array(CompletionItem), prefix : String,
              limit : Int32 = 12) : Array(CompletionItem)
      seen = Set(String).new
      combined = [] of CompletionItem
      remote.each { |item| combined << item if seen.add?(item.label) }
      local.each { |item| combined << item if seen.add?(item.label) }
      score_and_filter(combined, prefix, limit)
    end

    private def require_shard_context(buffer : CodeBuffer, cursor : Int32) : Tuple(Int32, String)?
      pt = buffer.point_for_byte(cursor)
      sb = buffer.line_start(pt.row)
      return if cursor <= sb
      line_prefix = buffer.text.byte_slice(sb, cursor - sb)
      match = line_prefix.match(/\A\s*require\s+"([^"]*)\z/)
      return unless match
      prefix = match[1]
      return if prefix.starts_with?('.') || prefix.starts_with?('/')
      {cursor - prefix.bytesize, prefix}
    end

    private def gather_shard_candidates : Array(CompletionItem)
      root = @workspace_root
      shard_yml_deps = root ? ShardDependencies.shard_yml_dependencies(root) : Set(String).new
      project_deps = root ? ShardDependencies.project_json_dependencies(root) : Set(String).new

      items = [] of CompletionItem
      seen = Set(String).new

      shard_yml_deps.to_a.sort!.each do |name|
        next unless seen.add?(name)
        items << CompletionItem.new(name, "shd", "shard.yml")
      end

      project_deps.to_a.sort!.each do |name|
        next unless seen.add?(name)
        is_builtin = @builtin_shards.has_key?(name)
        detail = is_builtin ? "project · +shard.yml" : "project"
        items << CompletionItem.new(name, "shd", detail, builtin_shard: is_builtin ? name : nil)
      end

      @builtin_shards.keys.sort!.each do |name|
        next unless seen.add?(name)
        items << CompletionItem.new(name, "shd", "built-in · +shard.yml", builtin_shard: name)
      end

      items
    end

    private def inside_comment_or_string?(buffer : CodeBuffer, cursor : Int32) : Bool
      tree = buffer.tree
      return false unless tree && cursor > 0
      probe = cursor - 1
      node = tree.root_node.descendant_for_byte_range(probe, cursor)
      while node
        t = node.type
        return false if t == "interpolation"
        return true if t == "comment" || t == "string" || t == "char" || t == "heredoc_body" || t == "regex"
        node = node.parent
      end
      false
    end

    private def gather_candidates(buffer : CodeBuffer, trigger : Symbol) : Array(CompletionItem)
      seen = Set(String).new
      items = [] of CompletionItem
      add = ->(item : CompletionItem) do
        items << item if seen.add?(item.label)
      end

      lang_id = buffer.language.try(&.id)
      if lang_id == "slang"
        Slang.candidates(buffer.text, &add)
        return items
      end
      if lang_id == "glsl"
        extract_glsl_symbols(buffer.text, &add)
        GLSL_BUILTINS.each { |fn| add.call(CompletionItem.new(fn, fn.starts_with?("gl_") ? "var" : "fn", "GLSL")) }
        GLSL_TYPES.each { |t| add.call(CompletionItem.new(t, "type", "GLSL")) }
        GLSL_KEYWORDS.each { |kw| add.call(CompletionItem.new(kw, "kw", "GLSL")) }
        return items
      elsif lang_id != "crystal" && !lang_id.nil?
        buffer.text.scan(/\b([a-zA-Z_][a-zA-Z0-9_-]{2,})\b/) do |m|
          add.call(CompletionItem.new(m[1], "var", lang_id))
        end
        return items
      end

      case trigger
      when :ivar
        buffer.text.scan(/@{1,2}[a-z_][a-zA-Z0-9_]*/) do |m|
          add.call(CompletionItem.new(m[0], "prop", "ivar"))
        end
      when :namespace
        extract_buffer_types(buffer.text, &add)
        @workspace_types.each { |it| add.call(it) }
        CRYSTAL_TYPES.each { |t| add.call(CompletionItem.new(t, "type", "Crystal")) }
      when :member
        extract_buffer_methods(buffer.text, &add)
        CRYSTAL_METHODS.each { |m| add.call(CompletionItem.new(m, "fn", "method")) }
        @workspace_methods.each { |it| add.call(it) }
      else
        extract_buffer_symbols(buffer.text, &add)
        CRYSTAL_KEYWORDS.each { |kw| add.call(CompletionItem.new(kw, "kw", "keyword")) }
        CRYSTAL_TYPES.each { |t| add.call(CompletionItem.new(t, "type", "Crystal")) }
        @workspace_types.each { |it| add.call(it) }
        @workspace_methods.each { |it| add.call(it) }
      end

      items
    end

    private def extract_buffer_types(text : String, &block : CompletionItem ->) : Nil
      text.scan(/^\s*(?:abstract\s+)?(class|struct|module|enum|alias|annotation)\s+([A-Z][a-zA-Z0-9_:]*)/m) do |m|
        kind = m[1] == "module" ? "mod" : "type"
        yield CompletionItem.new(m[2].split("::").last, kind, m[1])
      end
      text.scan(/\b([A-Z][A-Z0-9_]{2,})\b/) do |m|
        yield CompletionItem.new(m[1], "const", "const")
      end
    end

    private def extract_buffer_methods(text : String, &block : CompletionItem ->) : Nil
      text.scan(/^\s*(?:(?:private|protected|abstract)\s+)?def\s+(?:self\.)?([a-z_][a-zA-Z0-9_]*[?!]?)/m) do |m|
        yield CompletionItem.new(m[1], "fn", "def")
      end
      text.scan(/^\s*(?:class_)?(?:getter|setter|property)([?!]?)\s+([a-z_][a-zA-Z0-9_]*)/m) do |m|
        yield CompletionItem.new("#{m[2]}#{m[1]}", "prop", "property")
      end
    end

    private def extract_glsl_symbols(text : String, &block : CompletionItem ->) : Nil
      text.scan(/^\s*(?:float|int|uint|bool|void|vec[234]|ivec[234]|uvec[234]|mat[234])\s+([a-zA-Z_][a-zA-Z0-9_]*)\s*\(/m) do |m|
        yield CompletionItem.new(m[1], "fn", "glsl")
      end
      text.scan(/\b([a-zA-Z_][a-zA-Z0-9_]{2,})\b/) do |m|
        yield CompletionItem.new(m[1], "var", "local")
      end
    end

    private def extract_buffer_symbols(text : String, &block : CompletionItem ->) : Nil
      extract_buffer_types(text, &block)
      extract_buffer_methods(text, &block)
      text.scan(/\b([a-z_][a-zA-Z0-9_]{2,})\b/) do |m|
        yield CompletionItem.new(m[1], "var", "local")
      end
      text.scan(/\b([A-Z][a-zA-Z0-9_]+)\b/) do |m|
        yield CompletionItem.new(m[1], "type", "type")
      end
    end

    private def ensure_workspace_index : Nil
      return if @workspace_indexed
      @workspace_indexed = true
      root = @workspace_root
      return unless root && Dir.exists?(root)

      seen_types = Set(String).new
      seen_methods = Set(String).new
      scanned = 0
      scan_dir(root, seen_types, seen_methods, pointerof(scanned))
    end

    private def scan_dir(dir : String, seen_types : Set(String), seen_methods : Set(String), scanned : Pointer(Int32)) : Nil
      return if scanned.value >= 120
      Dir.each_child(dir) do |entry|
        break if scanned.value >= 120
        next if entry.starts_with?('.') || entry == "lib" || entry == "bin" || entry == "native" || entry == "assets"
        full = File.join(dir, entry)
        if File.directory?(full)
          scan_dir(full, seen_types, seen_methods, scanned)
        elsif entry.ends_with?(".cr")
          scanned.value += 1
          source = File.read(full) rescue next
          rel = File.basename(full)
          source.scan(/^\s*(?:abstract\s+)?(class|struct|module|enum)\s+([A-Z][a-zA-Z0-9_:]*)/m) do |m|
            name = m[2].split("::").last
            if seen_types.add?(name)
              @workspace_types << CompletionItem.new(name, m[1] == "module" ? "mod" : "type", rel)
            end
          end
          source.scan(/^\s*(?:(?:private|protected|abstract)\s+)?def\s+(?:self\.)?([a-z_][a-zA-Z0-9_]*[?!]?)/m) do |m|
            name = m[1]
            if seen_methods.add?(name)
              @workspace_methods << CompletionItem.new(name, "fn", rel)
            end
          end
        end
      end
    rescue
    end

    private def score_and_filter(candidates : Array(CompletionItem), prefix : String, limit : Int32) : Array(CompletionItem)
      return candidates.first(limit) if prefix.empty?
      down = prefix.downcase
      ranked = [] of Tuple(Int32, CompletionItem)
      candidates.each do |item|
        next if item.label == prefix
        label = item.label
        label_down = label.downcase
        score = if label.starts_with?(prefix)
                  1000 - label.size
                elsif label_down.starts_with?(down)
                  800 - label.size
                elsif idx = label_down.index(down)
                  500 - idx * 4 - label.size
                elsif fuzzy_match?(label_down, down)
                  200 - label.size
                else
                  nil
                end
        ranked << {score, item} if score
      end
      ranked.sort_by! { |(s, it)| {-s, it.label} }
      ranked.first(limit).map(&.[1])
    end

    private def fuzzy_match?(haystack : String, needle : String) : Bool
      ni = 0
      nbytes = needle.to_slice
      haystack.to_slice.each do |b|
        if b == nbytes[ni]
          ni += 1
          return true if ni >= nbytes.size
        end
      end
      false
    end
  end
end
