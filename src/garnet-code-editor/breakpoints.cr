module Garnet::CodeEditor
  # Source breakpoints, stored as one-based line numbers per absolute file
  # path. The editor gutter toggles them, a `DAP::Session` sends them to the
  # debugger, and the host can persist or display them. Every change bumps
  # `#revision`, so consumers notice changes by comparing revisions.
  #
  # ```
  # store = BreakpointStore.new
  # store.toggle("src/systems.cr", 42) # => true (now set)
  # store.lines("src/systems.cr")      # => [42]
  # ```
  class BreakpointStore
    getter revision : UInt64 = 0_u64
    @lines = {} of String => Set(Int32)
    @changed = {} of String => UInt64

    # Toggles a breakpoint on one-based *line* of *path*. Returns whether
    # the line now has a breakpoint.
    def toggle(path : String, line : Int32) : Bool
      if includes?(path, line)
        remove(path, line)
        false
      else
        add(path, line)
        true
      end
    end

    # Sets a breakpoint; does nothing when it is already set.
    def add(path : String, line : Int32) : Nil
      key = normalize(path)
      set = @lines[key] ||= Set(Int32).new
      touch(key) if set.add?(line)
    end

    # Clears a breakpoint; does nothing when it is not set.
    def remove(path : String, line : Int32) : Nil
      key = normalize(path)
      set = @lines[key]?
      return unless set && set.delete(line)
      @lines.delete(key) if set.empty?
      touch(key)
    end

    # Replaces every breakpoint in *path*.
    def set(path : String, lines : Enumerable(Int32)) : Nil
      key = normalize(path)
      updated = lines.to_set
      return if (@lines[key]? || Set(Int32).new) == updated
      if updated.empty?
        @lines.delete(key)
      else
        @lines[key] = updated
      end
      touch(key)
    end

    # Clears every breakpoint in every file.
    def clear : Nil
      @lines.keys.each { |key| set(key, [] of Int32) }
    end

    # Whether one-based *line* of *path* has a breakpoint.
    def includes?(path : String, line : Int32) : Bool
      @lines[normalize(path)]?.try(&.includes?(line)) || false
    end

    # Sorted breakpoint lines of *path*.
    def lines(path : String) : Array(Int32)
      @lines[normalize(path)]?.try(&.to_a.sort!) || [] of Int32
    end

    # Every file that has breakpoints.
    def paths : Array(String)
      @lines.keys
    end

    # Files whose breakpoints changed after *revision*, including files whose
    # last breakpoint was removed.
    def changed_since(revision : UInt64) : Array(String)
      @changed.compact_map { |path, rev| path if rev > revision }
    end

    # Total number of breakpoints.
    def size : Int32
      @lines.sum { |_, set| set.size }
    end

    private def touch(key : String) : Nil
      @revision += 1
      @changed[key] = @revision
    end

    private def normalize(path : String) : String
      File.expand_path(path)
    end
  end
end
