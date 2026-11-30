module Garnet::CodeEditor
  enum FileKind
    Text
    Image
    Binary

    def self.classify(path : String) : FileKind
      FileClassifier.classify(path)
    end
  end

  module FileClassifier
    IMAGE_EXTENSIONS = Set{
      ".png", ".jpg", ".jpeg", ".bmp", ".tga", ".gif", ".pnm", ".ppm", ".pgm",
    }

    BINARY_EXTENSIONS = Set{
      ".a", ".o", ".so", ".dylib", ".dll", ".exe", ".bin", ".glb", ".fbx",
      ".wav", ".ogg", ".mp3", ".flac", ".m4a", ".ttf", ".ttc", ".otf",
      ".woff", ".woff2", ".zip", ".tar", ".gz", ".xz", ".7z", ".pdf",
      ".ico", ".icns", ".skel", ".psd", ".ds_store", ".wasm",
    }

    TEXT_EXTENSIONS = Set{
      ".cr", ".ecr", ".glsl", ".vert", ".frag", ".comp", ".geom", ".tesc", ".tese",
      ".metal", ".hlsl", ".wgsl", ".md", ".markdown", ".json", ".gltf",
      ".yml", ".yaml", ".toml", ".xml", ".svg", ".plist",
      ".sh", ".bash", ".zsh", ".txt", ".csv", ".tsv", ".ini", ".cfg", ".conf",
      ".env", ".gitignore", ".atlas", ".c", ".h", ".cpp", ".hpp", ".m", ".mm",
      ".rb", ".py", ".js", ".ts", ".css", ".html", ".sql", ".lock",
    }

    TEXT_FILENAMES = Set{
      "build", "build-web", "build-ios", "build-desktop", "makefile",
      "dockerfile", "license", "readme", "gemfile", "rakefile", "shard.lock",
    }

    def self.classify(path : String) : FileKind
      base = File.basename(path).downcase
      return FileKind::Text if TEXT_FILENAMES.includes?(base)

      ext = File.extname(base)
      return FileKind::Image if IMAGE_EXTENSIONS.includes?(ext)
      return FileKind::Binary if BINARY_EXTENSIONS.includes?(ext)
      return FileKind::Text if TEXT_EXTENSIONS.includes?(ext)

      # Sniff up to 4 KB for unknown or extensionless files on disk
      if File.file?(path)
        begin
          File.open(path, "rb") do |io|
            buf = Bytes.new(4096)
            n = io.read(buf)
            return FileKind::Text if n == 0
            sample = buf[0, n]
            return FileKind::Binary if sample.includes?(0_u8)
            valid = String.new(sample).valid_encoding?
            if !valid && n >= 4
              valid = (1..3).any? { |trim| String.new(sample[0, n - trim]).valid_encoding? }
            end
            return valid ? FileKind::Text : FileKind::Binary
          end
        rescue
          return FileKind::Binary
        end
      end

      FileKind::Text
    end
  end
end
