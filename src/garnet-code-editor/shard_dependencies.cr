require "json"
require "yaml"

module Garnet::CodeEditor
  # Discovers project shard dependencies from `shard.yml` (and `garnet.project.json`)
  # alongside Garnet's built-in framework shards, and inserts missing built-in
  # dependencies into `shard.yml` without disturbing existing comments or formatting.
  module ShardDependencies
    # Built-in Garnet framework shards mapped to their canonical GitHub repositories.
    BUILTIN_SHARDS = {
      "garnet-ai"                   => "garnet-engine/ai",
      "garnet-animation"            => "garnet-engine/animation",
      "garnet-audio"                => "garnet-engine/audio",
      "garnet-audio-edit"           => "garnet-engine/audio-edit",
      "garnet-audio-scene"          => "garnet-engine/audio-scene",
      "garnet-behaviors"            => "garnet-engine/behaviors",
      "garnet-code-editor"          => "garnet-engine/code-editor",
      "garnet-color"                => "garnet-engine/color",
      "garnet-content"              => "garnet-engine/content",
      "garnet-ecs"                  => "garnet-engine/ecs",
      "garnet-effekseer"            => "garnet-engine/effekseer",
      "garnet-effekseer-scene"      => "garnet-engine/effekseer-scene",
      "garnet-engine"               => "garnet-engine/engine",
      "garnet-event"                => "garnet-engine/event",
      "garnet-expression"           => "garnet-engine/expression",
      "garnet-game-center"          => "garnet-engine/game-center",
      "garnet-gameplay"             => "garnet-engine/gameplay",
      "garnet-graphics"             => "garnet-engine/graphics",
      "garnet-graphics-stb"         => "garnet-engine/graphics-stb",
      "garnet-graphics-testing"     => "garnet-engine/graphics-testing",
      "garnet-input"                => "garnet-engine/input",
      "garnet-jobs"                 => "garnet-engine/jobs",
      "garnet-layout"               => "garnet-engine/layout",
      "garnet-localization"         => "garnet-engine/localization",
      "garnet-lottie"               => "garnet-engine/lottie",
      "garnet-lottie-scene"         => "garnet-engine/lottie-scene",
      "garnet-math"                 => "garnet-engine/math",
      "garnet-mesh-edit"            => "garnet-engine/mesh-edit",
      "garnet-model"                => "garnet-engine/model",
      "garnet-model-gltf"           => "garnet-engine/model-gltf",
      "garnet-model-scene"          => "garnet-engine/model-scene",
      "garnet-navigation"           => "garnet-engine/navigation",
      "garnet-net"                  => "garnet-engine/net",
      "garnet-particles"            => "garnet-engine/particles",
      "garnet-physics"              => "garnet-engine/physics",
      "garnet-physics-scene"        => "garnet-engine/physics-scene",
      "garnet-physics3d"            => "garnet-engine/physics3d",
      "garnet-physics3d-scene"      => "garnet-engine/physics3d-scene",
      "garnet-platform-glfw"        => "garnet-engine/platform-glfw",
      "garnet-platform-glfw-d3d12"  => "garnet-engine/platform-glfw-d3d12",
      "garnet-platform-glfw-vulkan" => "garnet-engine/platform-glfw-vulkan",
      "garnet-play-games"           => "garnet-engine/play-games",
      "garnet-raster"               => "garnet-engine/raster",
      "garnet-renderer-d3d12"       => "garnet-engine/renderer-d3d12",
      "garnet-renderer-gl"          => "garnet-engine/renderer-gl",
      "garnet-renderer-metal"       => "garnet-engine/renderer-metal",
      "garnet-renderer-vulkan"      => "garnet-engine/renderer-vulkan",
      "garnet-runtime"              => "garnet-engine/runtime",
      "garnet-scene"                => "garnet-engine/scene",
      "garnet-scene-data"           => "garnet-engine/scene-data",
      "garnet-services"             => "garnet-engine/services",
      "garnet-shader-compiler"      => "garnet-engine/shader-compiler",
      "garnet-simulation"           => "garnet-engine/simulation",
      "garnet-spine"                => "garnet-engine/spine",
      "garnet-spine-scene"          => "garnet-engine/spine-scene",
      "garnet-steam"                => "garnet-engine/steam",
      "garnet-storage"              => "garnet-engine/storage",
      "garnet-svg"                  => "garnet-engine/svg",
      "garnet-text"                 => "garnet-engine/text",
      "garnet-text-harfbuzz"        => "garnet-engine/text-harfbuzz",
      "garnet-text-layout"          => "garnet-engine/text-layout",
      "garnet-text-system"          => "garnet-engine/text-system",
      "garnet-tween"                => "garnet-engine/tween",
      "garnet-ui"                   => "garnet-engine/ui",
      "garnet-ui-glfw"              => "garnet-engine/ui-glfw",
      "garnet-ui-graph"             => "garnet-engine/ui-graph",
      "garnet-ui-raster"            => "garnet-engine/ui-raster",
      "garnet-ui-timeline"          => "garnet-engine/ui-timeline",
      "garnet-ui-waveform"          => "garnet-engine/ui-waveform",
      "garnet-vector"               => "garnet-engine/vector",
      "garnet-vector-clipper"       => "garnet-engine/vector-clipper",
      "garnet-video"                => "garnet-engine/video",
      "garnet-world"                => "garnet-engine/world",
    }

    # Returns all shard names declared under `dependencies` and
    # `development_dependencies` in `workspace_root/shard.yml`.
    def self.shard_yml_dependencies(workspace_root : String) : Set(String)
      deps = Set(String).new
      path = File.join(workspace_root, "shard.yml")
      return deps unless File.file?(path)
      begin
        collect_yaml_deps(YAML.parse(File.read(path)), deps)
      rescue
      end
      deps
    end

    # Returns shard names listed in `workspace_root/garnet.project.json`
    # (`dependencies` and target `dependencies`), if the project uses one.
    def self.project_json_dependencies(workspace_root : String) : Set(String)
      deps = Set(String).new
      path = File.join(workspace_root, "garnet.project.json")
      return deps unless File.file?(path)
      begin
        json = JSON.parse(File.read(path))
        collect_json_deps(json["dependencies"]?, deps)
        if targets = json["targets"]?.try(&.as_h?)
          targets.each_value { |target| collect_json_deps(target["dependencies"]?, deps) }
        end
      rescue
      end
      deps
    end

    # Adds built-in shard *shard_name* to `workspace_root/shard.yml` under
    # `dependencies:` if it is not already declared there (or in
    # `development_dependencies:`). Preserves existing comments and layout.
    # Returns `true` if `shard.yml` was modified.
    def self.ensure_dependency(workspace_root : String, shard_name : String,
                               builtins : Hash(String, String) = BUILTIN_SHARDS) : Bool
      repo = builtins[shard_name]?
      return false unless repo
      path = File.join(workspace_root, "shard.yml")
      return false unless File.file?(path)

      content = File.read(path)
      existing = Set(String).new
      collect_yaml_deps(YAML.parse(content), existing)
      return false if existing.includes?(shard_name)

      updated = insert_dependency_yaml(content, shard_name, repo)
      File.write(path, updated)
      true
    rescue
      false
    end

    # Inserts `shard_name: { github: repo }` into *content* without stripping
    # comments or reformatting unrelated YAML sections.
    def self.insert_dependency_yaml(content : String, shard_name : String, repo : String) : String
      lines = content.lines(chomp: false)
      entry = "  #{shard_name}:\n    github: #{repo}\n"

      if deps_idx = lines.index { |line| line.matches?(/\Adependencies:\s*(\{\s*\})?\s*(?:#.*)?\r?\n?\z/) }
        header = lines[deps_idx]
        if header.includes?("{}") || header.matches?(/\Adependencies:\s*\{\s*\}/)
          lines[deps_idx] = "dependencies:\n"
          lines.insert(deps_idx + 1, entry)
        else
          insert_at = find_block_end(lines, deps_idx + 1)
          ensure_trailing_newline(lines, insert_at - 1)
          lines.insert(insert_at, entry)
        end
        return lines.join
      end

      String.build do |io|
        io << content
        io << "\n" unless content.empty? || content.ends_with?('\n')
        io << "dependencies:\n"
        io << entry
      end
    end

    private def self.find_block_end(lines : Array(String), start_idx : Int32) : Int32
      idx = start_idx
      last_content = start_idx
      while idx < lines.size
        line = lines[idx]
        stripped = line.strip
        if stripped.empty? || stripped.starts_with?('#')
          idx += 1
          next
        end
        break unless line.starts_with?(' ') || line.starts_with?('\t')
        idx += 1
        last_content = idx
      end
      last_content
    end

    private def self.ensure_trailing_newline(lines : Array(String), idx : Int32) : Nil
      return unless idx >= 0 && idx < lines.size
      lines[idx] = "#{lines[idx]}\n" unless lines[idx].ends_with?('\n')
    end

    private def self.collect_yaml_deps(doc : YAML::Any, out_deps : Set(String)) : Nil
      {"dependencies", "development_dependencies"}.each do |section|
        if map = doc[section]?.try(&.as_h?)
          map.each_key do |key|
            name = key.as_s?
            out_deps << name if name && !name.empty?
          end
        end
      end
    end

    private def self.collect_json_deps(node : JSON::Any?, out_deps : Set(String)) : Nil
      return unless arr = node.try(&.as_a?)
      arr.each do |item|
        name = item.as_s?
        out_deps << name if name && !name.empty?
      end
    end
  end
end
