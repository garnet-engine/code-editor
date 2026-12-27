require "garnet-vector"
require "./theme"

module Garnet::CodeEditor
  # Crisp 16×16 filled vector icons for project files, folders, and game assets.
  # Shared by the Code tab's file navigator and open tabs, and by the Assets
  # mode's grid cards and list rows.
  module FileIcons
    record IconSpec, path : Garnet::Vector::Path, color : Garnet::Color

    private def self.hex(rgb : UInt32) : Garnet::Color
      SyntaxTheme.hex(rgb)
    end

    COLOR_CRYSTAL  = hex(0x7CC4FA_u32)
    COLOR_YAML     = hex(0xE06C75_u32)
    COLOR_JSON     = hex(0xE5C07B_u32)
    COLOR_SCENE    = hex(0xF6B47C_u32)
    COLOR_IMAGE    = hex(0x98C379_u32)
    COLOR_MODEL    = hex(0x56B6C2_u32)
    COLOR_SPINE    = hex(0xC678DD_u32)
    COLOR_SOUND    = hex(0x61AFEF_u32)
    COLOR_MUSIC    = hex(0xD18CE0_u32)
    COLOR_SFX      = hex(0xF0B27A_u32)
    COLOR_VOICE    = hex(0x73D0B8_u32)
    COLOR_MATERIAL = hex(0xE07A9A_u32)
    COLOR_DOCS     = hex(0x89A4C7_u32)
    COLOR_FOLDER   = hex(0x9AA3B5_u32)
    COLOR_GENERIC  = hex(0x7F8796_u32)

    # Crisp 10×10 "×" icon (single non-self-intersecting 12-vertex polygon).
    CLEAR_X = Garnet::Vector::Path.build do |path|
      path.move_to(1.4, 0.3)
      path.line_to(5.0, 3.9)
      path.line_to(8.6, 0.3)
      path.line_to(9.7, 1.4)
      path.line_to(6.1, 5.0)
      path.line_to(9.7, 8.6)
      path.line_to(8.6, 9.7)
      path.line_to(5.0, 6.1)
      path.line_to(1.4, 9.7)
      path.line_to(0.3, 8.6)
      path.line_to(3.9, 5.0)
      path.line_to(0.3, 1.4)
      path.close
    end

    # Closed folder silhouette.
    FOLDER_CLOSED = Garnet::Vector::Path.build do |path|
      path.move_to(1.0, 3.0)
      path.line_to(6.2, 3.0)
      path.line_to(7.6, 4.8)
      path.line_to(15.0, 4.8)
      path.line_to(15.0, 13.5)
      path.line_to(1.0, 13.5)
      path.close
    end

    # Open folder silhouette (back tab + angled front flap).
    FOLDER_OPEN = Garnet::Vector::Path.build do |path|
      path.move_to(1.0, 3.0)
      path.line_to(6.0, 3.0)
      path.line_to(7.4, 4.8)
      path.line_to(13.8, 4.8)
      path.line_to(13.8, 6.2)
      path.line_to(2.4, 6.2)
      path.line_to(1.0, 12.0)
      path.close

      path.move_to(2.8, 7.2)
      path.line_to(15.4, 7.2)
      path.line_to(13.8, 13.5)
      path.line_to(1.2, 13.5)
      path.close
    end

    # Crystal (.cr): three-facet crystal gem.
    CRYSTAL = Garnet::Vector::Path.build do |path|
      # Crown facet
      path.move_to(8.0, 1.0)
      path.line_to(14.2, 5.4)
      path.line_to(8.0, 7.3)
      path.line_to(1.8, 5.4)
      path.close
      # Left prism facet
      path.move_to(1.6, 6.3)
      path.line_to(7.4, 8.1)
      path.line_to(7.4, 15.0)
      path.close
      # Right prism facet
      path.move_to(14.4, 6.3)
      path.line_to(8.6, 15.0)
      path.line_to(8.6, 8.1)
      path.close
    end

    # YAML (.yml / .yaml): structured indented key/value hierarchy.
    YAML = Garnet::Vector::Path.build do |path|
      path.rect(1.0, 1.6, 9.2, 2.2)
      path.rect(3.4, 5.6, 2.2, 2.2)
      path.rect(6.8, 5.6, 8.2, 2.2)
      path.rect(3.4, 9.4, 2.2, 2.2)
      path.rect(6.8, 9.4, 6.6, 2.2)
      path.rect(1.0, 13.0, 7.8, 2.2)
    end

    # JSON (.json): curly braces with center colon.
    JSON = Garnet::Vector::Path.build do |path|
      # Left brace "{"
      path.move_to(6.2, 1.5)
      path.line_to(6.2, 3.3)
      path.line_to(4.6, 3.3)
      path.line_to(4.6, 6.6)
      path.line_to(2.8, 8.0)
      path.line_to(4.6, 9.4)
      path.line_to(4.6, 12.7)
      path.line_to(6.2, 12.7)
      path.line_to(6.2, 14.5)
      path.line_to(4.0, 14.5)
      path.line_to(2.8, 13.3)
      path.line_to(2.8, 9.8)
      path.line_to(1.2, 8.5)
      path.line_to(1.2, 7.5)
      path.line_to(2.8, 6.2)
      path.line_to(2.8, 2.7)
      path.line_to(4.0, 1.5)
      path.close
      # Right brace "}"
      path.move_to(9.8, 1.5)
      path.line_to(12.0, 1.5)
      path.line_to(13.2, 2.7)
      path.line_to(13.2, 6.2)
      path.line_to(14.8, 7.5)
      path.line_to(14.8, 8.5)
      path.line_to(13.2, 9.8)
      path.line_to(13.2, 13.3)
      path.line_to(12.0, 14.5)
      path.line_to(9.8, 14.5)
      path.line_to(9.8, 12.7)
      path.line_to(11.4, 12.7)
      path.line_to(11.4, 9.4)
      path.line_to(13.2, 8.0)
      path.line_to(11.4, 6.6)
      path.line_to(11.4, 3.3)
      path.line_to(9.8, 3.3)
      path.close
      # Colon dots
      path.circle(8.0, 6.2, 1.0)
      path.circle(8.0, 9.8, 1.0)
    end

    # Scene (.scene.json): framed stage with play triangle.
    SCENE = Garnet::Vector::Path.build do |path|
      path.rect(1.0, 2.0, 14.0, 1.6)
      path.rect(1.0, 12.4, 14.0, 1.6)
      path.rect(1.0, 3.6, 1.6, 8.8)
      path.rect(13.4, 3.6, 1.6, 8.8)
      path.move_to(6.0, 5.2)
      path.line_to(11.2, 8.0)
      path.line_to(6.0, 10.8)
      path.close
    end

    # Image / texture (.png, .jpg, .webp, ...): framed mountain + sun.
    IMAGE = Garnet::Vector::Path.build do |path|
      path.rect(1.0, 2.0, 14.0, 1.6)
      path.rect(1.0, 12.4, 14.0, 1.6)
      path.rect(1.0, 3.6, 1.6, 8.8)
      path.rect(13.4, 3.6, 1.6, 8.8)
      path.circle(5.3, 6.1, 1.3)
      path.move_to(3.1, 11.9)
      path.line_to(6.3, 8.3)
      path.line_to(8.5, 10.3)
      path.line_to(10.7, 7.2)
      path.line_to(12.9, 11.9)
      path.close
    end

    # 3D Model (.glb, .gltf, .obj, .fbx): isometric 3-face cube.
    MODEL = Garnet::Vector::Path.build do |path|
      # Top face
      path.move_to(8.0, 1.0)
      path.line_to(14.3, 4.4)
      path.line_to(8.0, 7.8)
      path.line_to(1.7, 4.4)
      path.close
      # Left face
      path.move_to(1.2, 5.3)
      path.line_to(7.5, 8.7)
      path.line_to(7.5, 15.0)
      path.line_to(1.2, 11.6)
      path.close
      # Right face
      path.move_to(14.8, 5.3)
      path.line_to(14.8, 11.6)
      path.line_to(8.5, 15.0)
      path.line_to(8.5, 8.7)
      path.close
    end

    # Spine / skeleton animation (.skel, .atlas, spine json): articulated bone chain.
    SPINE = Garnet::Vector::Path.build do |path|
      path.circle(3.4, 12.6, 2.1)
      path.circle(9.0, 7.0, 1.9)
      path.circle(13.3, 2.7, 1.5)
      # Lower bone segment
      path.move_to(4.2, 10.6)
      path.line_to(8.1, 6.7)
      path.line_to(9.3, 7.9)
      path.line_to(5.4, 11.8)
      path.close
      # Upper bone segment
      path.move_to(9.8, 5.2)
      path.line_to(12.4, 2.6)
      path.line_to(13.4, 3.6)
      path.line_to(10.8, 6.2)
      path.close
    end

    # Sound clip (.wav, .ogg, .flac, .mp3): speaker cone + sound waves.
    SOUND = Garnet::Vector::Path.build do |path|
      path.move_to(1.4, 5.6)
      path.line_to(4.5, 5.6)
      path.line_to(8.4, 2.4)
      path.line_to(8.4, 13.6)
      path.line_to(4.5, 10.4)
      path.line_to(1.4, 10.4)
      path.close
      path.rect(10.4, 5.2, 1.6, 5.6)
      path.rect(13.0, 3.0, 1.6, 10.0)
    end

    # Adaptive Music (.music.json): beamed eighth notes.
    MUSIC = Garnet::Vector::Path.build do |path|
      path.circle(4.0, 12.3, 2.2)
      path.circle(11.8, 10.9, 2.2)
      path.move_to(5.0, 3.2)
      path.line_to(14.0, 1.5)
      path.line_to(14.0, 10.9)
      path.line_to(12.4, 10.9)
      path.line_to(12.4, 3.9)
      path.line_to(6.4, 5.0)
      path.line_to(6.4, 12.3)
      path.line_to(5.0, 12.3)
      path.close
    end

    # SFX Bank (.sfxbank.json): 5-bar symmetric waveform.
    SFX_BANK = Garnet::Vector::Path.build do |path|
      path.rect(1.0, 6.0, 2.0, 4.0)
      path.rect(4.0, 3.5, 2.0, 9.0)
      path.rect(7.0, 1.5, 2.0, 13.0)
      path.rect(10.0, 4.0, 2.0, 8.0)
      path.rect(13.0, 5.5, 2.0, 5.0)
    end

    # Dialogue / voice pack (.voice.json): speech bubble.
    VOICE = Garnet::Vector::Path.build do |path|
      path.move_to(1.5, 2.4)
      path.line_to(14.5, 2.4)
      path.line_to(14.5, 11.2)
      path.line_to(6.6, 11.2)
      path.line_to(3.0, 14.5)
      path.line_to(3.9, 11.2)
      path.line_to(1.5, 11.2)
      path.close
    end

    # Material / shader (.mat.json, .glsl, .wgsl): 2×2 checkered swatch.
    MATERIAL = Garnet::Vector::Path.build do |path|
      path.rect(1.5, 1.5, 6.0, 6.0)
      path.rect(8.5, 8.5, 6.0, 6.0)
      # Outlined top-right tile
      path.rect(8.5, 1.5, 6.0, 1.4)
      path.rect(8.5, 6.1, 6.0, 1.4)
      path.rect(8.5, 2.9, 1.4, 3.2)
      path.rect(13.1, 2.9, 1.4, 3.2)
      # Outlined bottom-left tile
      path.rect(1.5, 8.5, 6.0, 1.4)
      path.rect(1.5, 13.1, 6.0, 1.4)
      path.rect(1.5, 9.9, 1.4, 3.2)
      path.rect(6.1, 9.9, 1.4, 3.2)
    end

    # Markdown / text / config docs (.md, .txt, .toml, .lock): page with text lines.
    DOCS = Garnet::Vector::Path.build do |path|
      # Outer page border (left, top, bottom, right)
      path.rect(2.2, 1.4, 11.6, 1.5)
      path.rect(2.2, 13.1, 11.6, 1.5)
      path.rect(2.2, 2.9, 1.5, 10.2)
      path.rect(12.3, 2.9, 1.5, 10.2)
      # Three text lines inside
      path.rect(5.0, 5.0, 6.0, 1.4)
      path.rect(5.0, 7.5, 6.0, 1.4)
      path.rect(5.0, 10.0, 4.2, 1.4)
    end

    # Generic file fallback: dog-eared page.
    GENERIC_FILE = Garnet::Vector::Path.build do |path|
      path.move_to(2.5, 1.5)
      path.line_to(9.8, 1.5)
      path.line_to(9.8, 5.2)
      path.line_to(13.5, 5.2)
      path.line_to(13.5, 14.5)
      path.line_to(2.5, 14.5)
      path.close
      path.move_to(10.6, 1.5)
      path.line_to(13.5, 4.4)
      path.line_to(10.6, 4.4)
      path.close
    end

    def self.folder(open : Bool) : IconSpec
      IconSpec.new(open ? FOLDER_OPEN : FOLDER_CLOSED, COLOR_FOLDER)
    end

    # Returns the icon and accent color for *filename* (a basename or full path).
    def self.for_path(filename : String) : IconSpec
      lower = File.basename(filename).downcase
      if spec = for_compound_suffix(lower)
        return spec
      end
      if lower.ends_with?(".json") && File.basename(filename) != filename
        atlas = filename[0, filename.size - 5] + ".atlas"
        return IconSpec.new(SPINE, COLOR_SPINE) if File.file?(atlas)
      end
      for_extension(File.extname(lower))
    end

    private ASSET_KIND_ICONS = {
      "scene"    => IconSpec.new(SCENE, COLOR_SCENE),
      "model"    => IconSpec.new(MODEL, COLOR_MODEL),
      "spine"    => IconSpec.new(SPINE, COLOR_SPINE),
      "texture"  => IconSpec.new(IMAGE, COLOR_IMAGE),
      "material" => IconSpec.new(MATERIAL, COLOR_MATERIAL),
      "music"    => IconSpec.new(MUSIC, COLOR_MUSIC),
      "sfxbank"  => IconSpec.new(SFX_BANK, COLOR_SFX),
      "voice"    => IconSpec.new(VOICE, COLOR_VOICE),
      "sound"    => IconSpec.new(SOUND, COLOR_SOUND),
      "audio"    => IconSpec.new(SOUND, COLOR_SOUND),
      "mixer"    => IconSpec.new(SOUND, COLOR_SOUND),
    }

    # Returns the icon and accent color for an asset database *kind* (with *path*
    # fallback for finer distinctions like `.yml` vs `.json`).
    def self.for_asset_kind(kind : String, path : String = "") : IconSpec
      if spec = ASSET_KIND_ICONS[kind]?
        return spec
      end
      path.empty? ? IconSpec.new(JSON, COLOR_JSON) : for_path(path)
    end

    private def self.for_compound_suffix(lower : String) : IconSpec?
      return IconSpec.new(SCENE, COLOR_SCENE) if lower.ends_with?(".scene.json")
      return IconSpec.new(MUSIC, COLOR_MUSIC) if lower.ends_with?(".music.json") || lower.ends_with?(".musicstems.json")
      return IconSpec.new(SFX_BANK, COLOR_SFX) if lower.ends_with?(".sfxbank.json")
      return IconSpec.new(VOICE, COLOR_VOICE) if lower.ends_with?(".voice.json") || lower.ends_with?("_voice.json")
      return IconSpec.new(MATERIAL, COLOR_MATERIAL) if lower.ends_with?(".mat.json") || lower.ends_with?(".material.json")
      return IconSpec.new(SPINE, COLOR_SPINE) if lower.ends_with?(".anim.json")
      nil
    end

    private def self.for_extension(ext : String) : IconSpec
      case ext
      when ".cr"
        IconSpec.new(CRYSTAL, COLOR_CRYSTAL)
      when ".yml", ".yaml"
        IconSpec.new(YAML, COLOR_YAML)
      when ".json"
        IconSpec.new(JSON, COLOR_JSON)
      when ".png", ".jpg", ".jpeg", ".webp", ".bmp", ".tga", ".gif", ".svg", ".psd", ".ktx2"
        IconSpec.new(IMAGE, COLOR_IMAGE)
      when ".glb", ".gltf", ".obj", ".fbx", ".dae", ".stl"
        IconSpec.new(MODEL, COLOR_MODEL)
      when ".skel", ".atlas"
        IconSpec.new(SPINE, COLOR_SPINE)
      when ".wav", ".ogg", ".flac", ".mp3", ".opus", ".aiff", ".aif", ".caf", ".aac", ".m4a"
        IconSpec.new(SOUND, COLOR_SOUND)
      when ".material", ".mat", ".slang", ".glsl", ".vert", ".frag", ".wgsl", ".shader"
        IconSpec.new(MATERIAL, COLOR_MATERIAL)
      when ".md", ".markdown", ".txt", ".rst", ".toml", ".ini", ".cfg", ".lock"
        IconSpec.new(DOCS, COLOR_DOCS)
      else
        IconSpec.new(GENERIC_FILE, COLOR_GENERIC)
      end
    end
  end
end
