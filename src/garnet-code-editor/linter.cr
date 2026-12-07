require "json"
require "file_utils"
require "./lsp/protocol"

module Garnet::CodeEditor
  # Background code linter and Crystal type-checker for `CodePane`.
  #
  # Prioritizes the active file first:
  # 1. Instant in-memory JSON syntax validation for `.json` buffers.
  # 2. Fast single-file `ameba --format json` on the active `.cr` buffer
  #    (including unsaved edits via a temp file) before any workspace sweep.
  # 3. Semantic type-checking via `crystal build --no-codegen -f json` using
  #    the project's `CRYSTAL_PATH` and target flags (feeding unsaved edits
  #    via `--stdin-filename` when checking the active buffer directly),
  #    canceling any older in-flight compiler run when newer edits arrive.
  # 4. Lower-priority workspace-wide Ameba sweep once the active file finishes.
  #
  # Results are filtered to files inside `#workspace_root` (excluding `lib/`
  # and `.garnet/`) and collected on `#poll` without blocking the UI loop.
  class CodeLinter
    # Delay after the last edit before linting an unsaved buffer with Ameba.
    LINT_DELAY = 450.milliseconds
    # Delay after the last edit before re-running Crystal semantic type-check.
    TYPECHECK_DELAY = 650.milliseconds

    private enum JobKind
      AmebaFile
      AmebaWorkspace
      CrystalTypecheck
    end

    private record CompletedJob, kind : JobKind, target_path : String?,
      diagnostics : Hash(String, Array(LSP::Diagnostic)), generation : UInt64

    getter workspace_root : String?
    getter? enabled : Bool = true
    getter revision : UInt64 = 0_u64
    property ameba_command : String? = nil
    property crystal_command : String? = nil
    property crystal_flags : Array(String) = [] of String
    property crystal_entry : String? = nil

    @crystal_env : Hash(String, String)? = nil
    @ameba_diagnostics = {} of String => Array(LSP::Diagnostic)
    @crystal_diagnostics = {} of String => Array(LSP::Diagnostic)
    @json_diagnostics = {} of String => Array(LSP::Diagnostic)
    @diagnostics = {} of String => Array(LSP::Diagnostic)

    @lock = Thread::Mutex.new
    @proc_lock = Thread::Mutex.new
    @completed = [] of CompletedJob
    @has_completed = Atomic(Bool).new(false)
    @in_flight = Atomic(Int32).new(0)
    @active_ameba_in_flight = Atomic(Int32).new(0)
    @crystal_in_flight = Atomic(Int32).new(0)
    @active_crystal_process : Process? = nil

    @generation = 0_u64
    @crystal_generation = 0_u64
    @workspace_swept = false
    @workspace_sweep_queued = false
    @crystal_checked_target : String? = nil
    @crystal_needs_initial_check = true
    @tracked = {} of String => Tuple(UInt64, Time::Instant, Bool, Bool)
    @last_active_path : String? = nil

    def initialize(@workspace_root : String? = nil, @ameba_command : String? = nil,
                   @crystal_command : String? = nil)
      @ameba_command ||= discover_ameba(@workspace_root)
      @crystal_command ||= discover_crystal
    end

    def workspace_root=(root : String?) : String?
      return @workspace_root if @workspace_root == root
      @workspace_root = root
      @ameba_command = discover_ameba(root) if @ameba_command.nil?
      @workspace_swept = false
      @workspace_sweep_queued = false
      @crystal_checked_target = nil
      @crystal_needs_initial_check = true
      @workspace_root
    end

    def crystal_env : Hash(String, String)?
      @crystal_env
    end

    def crystal_env=(env : Hash(String, String)?) : Hash(String, String)?
      return @crystal_env if @crystal_env == env
      @crystal_env = env
      @crystal_needs_initial_check = true if env
      @crystal_env
    end

    def enabled=(value : Bool) : Bool
      return @enabled if @enabled == value
      @enabled = value
      if !value
        cancel_crystal_process
        @ameba_diagnostics.clear
        @crystal_diagnostics.clear
        @json_diagnostics.clear
        @diagnostics.clear
        @revision &+= 1
      else
        @workspace_swept = false
        @workspace_sweep_queued = false
        @crystal_checked_target = nil
        @crystal_needs_initial_check = true
        @tracked.clear
        @revision &+= 1
      end
      @enabled
    end

    def running? : Bool
      @in_flight.get > 0
    end

    def typechecking? : Bool
      @crystal_in_flight.get > 0
    end

    def ameba_available? : Bool
      !@ameba_command.nil?
    end

    def crystal_available? : Bool
      !@crystal_command.nil?
    end

    # Diagnostics keyed by expanded file path (merged from JSON, Ameba, and Crystal).
    def diagnostics : Hash(String, Array(LSP::Diagnostic))
      @diagnostics
    end

    def diagnostics_for(path : String) : Array(LSP::Diagnostic)
      @diagnostics[File.expand_path(path)]? || [] of LSP::Diagnostic
    end

    # Returns whether *path* belongs to the project under *root*, excluding
    # external files (such as Crystal stdlib) and vendored/build directories
    # (`lib/`, `.garnet/`).
    def self.in_project?(path : String, root : String?) : Bool
      return true unless root
      norm_root = File.expand_path(root)
      norm_path = File.expand_path(path)
      rel = relative_subpath(norm_path, norm_root)
      if rel.nil? && File.exists?(norm_root) && File.exists?(norm_path)
        real_root = File.realpath(norm_root) rescue norm_root
        real_path = File.realpath(norm_path) rescue norm_path
        rel = relative_subpath(real_path, real_root)
      end
      return false unless rel
      first = rel.split(File::SEPARATOR, 2).first?
      return false if first == "lib" || first == ".garnet"
      true
    end

    private def self.relative_subpath(path : String, root : String) : String?
      prefix = root.ends_with?(File::SEPARATOR) ? root : "#{root}#{File::SEPARATOR}"
      return path[prefix.size..] if path.starts_with?(prefix)
      nil
    end

    # Triggers a fresh workspace-wide Ameba lint pass on a background fiber.
    def lint_workspace : Nil
      return unless @enabled
      root = @workspace_root
      cmd = @ameba_command
      return unless root && cmd && Dir.exists?(root)
      @workspace_swept = true
      @workspace_sweep_queued = false
      gen = (@generation &+= 1)
      @in_flight.add(1)
      ::spawn(name: "garnet-code-lint-workspace") do
        begin
          results = run_ameba(cmd, root, [root], nil)
          push_completed(CompletedJob.new(JobKind::AmebaWorkspace, nil, results, gen))
        rescue
          push_completed(CompletedJob.new(JobKind::AmebaWorkspace, nil, {} of String => Array(LSP::Diagnostic), gen))
        ensure
          @in_flight.sub(1)
        end
      end
    end

    # Triggers an immediate lint pass for a single file or unsaved buffer text.
    def lint_file(path : String, text : String? = nil) : Nil
      return unless @enabled
      norm = File.expand_path(path)
      return unless CodeLinter.in_project?(norm, @workspace_root)
      ext = File.extname(norm).downcase
      if ext == ".json"
        source = text || (File.file?(norm) ? File.read(norm) : "")
        set_json_diagnostics(norm, CodeLinter.lint_json(source))
        return
      end
      return unless ext == ".cr"
      cmd = @ameba_command
      return unless cmd
      root = @workspace_root || File.dirname(norm)
      gen = (@generation &+= 1)
      @in_flight.add(1)
      @active_ameba_in_flight.add(1)
      ::spawn(name: "garnet-code-lint-file") do
        begin
          results = if content = text
                      lint_unsaved_crystal(cmd, root, norm, content)
                    else
                      run_ameba(cmd, root, [norm], norm)
                    end
          push_completed(CompletedJob.new(JobKind::AmebaFile, norm, results, gen))
        rescue
          push_completed(CompletedJob.new(JobKind::AmebaFile, norm, {} of String => Array(LSP::Diagnostic), gen))
        ensure
          @active_ameba_in_flight.sub(1)
          @in_flight.sub(1)
        end
      end
    end

    # Runs `crystal build --no-codegen -f json` in the background, prioritizing
    # *active_path* when it is a standalone/entry/spec Crystal file and using
    # `--stdin-filename` when the checked file has unsaved edits. Cancels any
    # older in-flight type-check process so newer edits take precedence.
    def typecheck_crystal(active_path : String? = nil, buffers : Array(CodeBuffer) = [] of CodeBuffer) : Nil
      return unless @enabled
      cmd = @crystal_command
      root = @workspace_root
      return unless cmd && root && Dir.exists?(root)
      target = resolve_typecheck_target(active_path, root)
      return unless target && File.file?(target)

      stdin_text : String? = nil
      buffers.each do |buf|
        bp = buf.path || next
        if File.expand_path(bp) == target && buf.dirty?
          stdin_text = buf.text
          break
        end
      end

      @crystal_checked_target = target
      @crystal_needs_initial_check = false
      cancel_crystal_process

      gen = (@crystal_generation &+= 1)
      flags = @crystal_flags.dup
      env = @crystal_env.try(&.dup)
      @in_flight.add(1)
      @crystal_in_flight.add(1)
      ::spawn(name: "garnet-code-crystal-check") do
        begin
          results = run_crystal_check(cmd, root, target, flags, env, stdin_text, gen)
          if results
            push_completed(CompletedJob.new(JobKind::CrystalTypecheck, target, results, gen))
          end
        rescue
          # Ignore transient process/cancellation failures; keep last good diagnostics if canceled.
        ensure
          @crystal_in_flight.sub(1)
          @in_flight.sub(1)
        end
      end
    end

    # Runs a prioritized full check: active file fast lint and Crystal
    # semantic type-check first, queuing the workspace Ameba sweep after.
    def run_prioritized(active_buffer : CodeBuffer?, buffers : Array(CodeBuffer)) : Nil
      return unless @enabled
      active_path = active_buffer.try(&.path).try { |p| File.expand_path(p) }
      if active_buffer && active_path && CodeLinter.in_project?(active_path, @workspace_root)
        lint_file(active_path, active_buffer.dirty? ? active_buffer.text : nil)
      end
      typecheck_crystal(active_path, buffers) if can_typecheck?
      @workspace_sweep_queued = true
      if @active_ameba_in_flight.get == 0
        lint_workspace
      end
    end

    # Polls completed background lint jobs and schedules prioritized active-file checks.
    def poll(buffers : Array(CodeBuffer), active_buffer : CodeBuffer?, saved_paths : Set(String),
             now : Time::Instant = Time.instant) : Nil
      drain_completed
      return unless @enabled

      # 1. Lint any open JSON buffers in memory immediately (microsecond cost).
      buffers.each do |buf|
        path = buf.path || next
        norm = File.expand_path(path)
        next unless File.extname(norm).downcase == ".json"
        next unless CodeLinter.in_project?(norm, @workspace_root)
        entry = @tracked[norm]?
        if entry.nil? || entry[0] != buf.revision
          @tracked[norm] = {buf.revision, now, true, true}
          set_json_diagnostics(norm, CodeLinter.lint_json(buf.text))
        end
      end

      # 2. Prioritize the currently active buffer before workspace-wide sweeps.
      active_norm : String? = nil
      if buf = active_buffer
        if path = buf.path
          norm = File.expand_path(path)
          active_norm = norm
          if File.extname(norm).downcase == ".cr" && CodeLinter.in_project?(norm, @workspace_root)
            switched = @last_active_path != norm
            @last_active_path = norm
            saved = saved_paths.includes?(norm)
            entry = @tracked[norm]?
            if entry.nil?
              # Brand new active .cr file: lint it immediately (Priority 1) before workspace sweep.
              lint_file(norm, buf.dirty? ? buf.text : nil)
              direct = direct_typecheck_file?(norm)
              should_tc = @crystal_needs_initial_check || (direct && @crystal_checked_target != norm)
              if should_tc && can_typecheck?
                typecheck_crystal(norm, buffers)
                @tracked[norm] = {buf.revision, now, true, true}
              else
                @tracked[norm] = {buf.revision, now, true, !direct}
              end
            else
              rev, changed_at, ameba_done, crystal_done = entry
              if saved
                @tracked[norm] = {buf.revision, now, true, true}
                lint_file(norm, buf.dirty? ? buf.text : nil)
                typecheck_crystal(norm, buffers) if can_typecheck?
              elsif rev != buf.revision
                @tracked[norm] = {buf.revision, now, false, false}
              else
                if !ameba_done && now - changed_at >= LINT_DELAY
                  ameba_done = true
                  @tracked[norm] = {buf.revision, changed_at, ameba_done, crystal_done}
                  lint_file(norm, buf.dirty? ? buf.text : nil)
                end
                if !crystal_done && direct_typecheck_file?(norm) && can_typecheck? && now - changed_at >= TYPECHECK_DELAY
                  crystal_done = true
                  @tracked[norm] = {buf.revision, changed_at, ameba_done, crystal_done}
                  typecheck_crystal(norm, buffers)
                elsif switched && can_typecheck? && (@crystal_needs_initial_check || (direct_typecheck_file?(norm) && @crystal_checked_target != norm))
                  typecheck_crystal(norm, buffers)
                  @tracked[norm] = {buf.revision, changed_at, ameba_done, true}
                end
              end
            end
          else
            @last_active_path = norm
          end
        end
      end

      # 3. Trigger initial Crystal type-check once `garnet env` arrives.
      if @crystal_needs_initial_check && can_typecheck?
        typecheck_crystal(active_norm, buffers)
      end

      # 4. Also lint & typecheck any other saved files immediately.
      saved_cr = false
      saved_paths.each do |saved_path|
        next if active_norm == saved_path
        next unless CodeLinter.in_project?(saved_path, @workspace_root)
        lint_file(saved_path, nil)
        saved_cr = true if File.extname(saved_path).downcase == ".cr"
      end
      if saved_cr && can_typecheck?
        typecheck_crystal(active_norm, buffers)
      end

      # 5. Defer lower-priority workspace Ameba sweep until active-file Ameba finishes.
      if (!@workspace_swept || @workspace_sweep_queued) && @workspace_root && @ameba_command && @active_ameba_in_flight.get == 0
        lint_workspace
      end

      # Prune tracked entries for closed files.
      open_paths = Set(String).new
      buffers.each { |b| b.path.try { |p| open_paths << File.expand_path(p) } }
      @tracked.reject! { |k, _| !open_paths.includes?(k) }
    end

    # Terminates any active Crystal compiler child process (e.g. on shutdown).
    def cancel_crystal_process : Nil
      proc = @proc_lock.synchronize do
        p = @active_crystal_process
        @active_crystal_process = nil
        p
      end
      proc.try do |p|
        p.terminate unless p.terminated?
      rescue
        nil
      end
    end

    # Validates JSON syntax in memory and returns zero or one syntax error diagnostic.
    def self.lint_json(text : String) : Array(LSP::Diagnostic)
      return [] of LSP::Diagnostic if text.strip.empty?
      JSON.parse(text)
      [] of LSP::Diagnostic
    rescue ex : JSON::ParseException
      line = {(ex.line_number || 1) - 1, 0}.max
      col = {(ex.column_number || 1) - 1, 0}.max
      range = LSP::TextRange.new(LSP::Position.new(line, col), LSP::Position.new(line, col + 1))
      msg = ex.message || "Invalid JSON"
      [LSP::Diagnostic.new(range, LSP::Severity::Error, msg, source: "json", code: "JSON/Syntax")]
    end

    # Parses `crystal build --no-codegen -f json` output into path-keyed
    # `LSP::Diagnostic` lists, excluding files outside *root*.
    def self.parse_crystal_json(json_text : String, root : String) : Hash(String, Array(LSP::Diagnostic))
      result = {} of String => Array(LSP::Diagnostic)
      trimmed = json_text.strip
      return result if trimmed.empty?
      start = trimmed.index('[')
      return result unless start
      parsed = JSON.parse(trimmed[start..])
      items = parsed.as_a? || return result
      items.each do |item|
        raw_file = item["file"]?.try(&.as_s?) || next
        next if raw_file.empty?
        path = File.expand_path(raw_file, root)
        next unless in_project?(path, root)
        message = item["message"]?.try(&.as_s?) || next
        line = {(item["line"]?.try(&.as_i?) || 1) - 1, 0}.max
        col = {(item["column"]?.try(&.as_i?) || 1) - 1, 0}.max
        size = item["size"]?.try(&.as_i?) || 1
        span = size > 0 ? size : 1
        start_pos = LSP::Position.new(line, col)
        end_pos = LSP::Position.new(line, col + span)
        diag = LSP::Diagnostic.new(
          LSP::TextRange.new(start_pos, end_pos),
          LSP::Severity::Error,
          message,
          source: "crystal"
        )
        list = result[path] ||= [] of LSP::Diagnostic
        dup = list.any? { |e| e.range.start.line == line && e.range.start.character == col && e.message == message }
        list << diag unless dup
      end
      result
    rescue JSON::ParseException
      result || {} of String => Array(LSP::Diagnostic)
    end

    # Parses `ameba --format json` output into path-keyed `LSP::Diagnostic` lists.
    def self.parse_ameba_json(json_text : String, root : String, override_path : String? = nil) : Hash(String, Array(LSP::Diagnostic))
      result = {} of String => Array(LSP::Diagnostic)
      trimmed = json_text.strip
      return result if trimmed.empty?
      # Ameba occasionally writes non-JSON lines before the JSON object; locate the payload.
      start = trimmed.index('{')
      return result unless start
      parsed = JSON.parse(trimmed[start..])
      sources = parsed["sources"]?.try(&.as_a?) || return result
      sources.each do |source|
        raw_path = source["path"]?.try(&.as_s?) || next
        path = override_path || File.expand_path(raw_path, root)
        next unless in_project?(path, root)
        issues = source["issues"]?.try(&.as_a?) || [] of JSON::Any
        diags = issues.compact_map do |issue|
          message = issue["message"]?.try(&.as_s?) || next
          rule = issue["rule_name"]?.try(&.as_s?)
          sev = case issue["severity"]?.try(&.as_s?)
                when "Error"      then LSP::Severity::Error
                when "Warning"    then LSP::Severity::Warning
                when "Convention" then LSP::Severity::Information
                else                   LSP::Severity::Warning
                end
          loc = issue["location"]?
          start_line = (loc.try(&.[]?("line").try(&.as_i?)) || 1) - 1
          start_col = (loc.try(&.[]?("column").try(&.as_i?)) || 1) - 1
          end_loc = issue["end_location"]?
          end_line = (end_loc.try(&.[]?("line").try(&.as_i?)) || (start_line + 1)) - 1
          end_col_raw = end_loc.try(&.[]?("column").try(&.as_i?))
          # Ameba's end column is inclusive; LSP's end column is exclusive.
          end_col = end_col_raw ? end_col_raw : start_col + 1
          start_pos = LSP::Position.new({start_line, 0}.max, {start_col, 0}.max)
          end_pos = LSP::Position.new({end_line, start_pos.line}.max, {end_col, start_pos.character + 1}.max)
          full_msg = rule ? "#{message} (#{rule})" : message
          LSP::Diagnostic.new(LSP::TextRange.new(start_pos, end_pos), sev, full_msg, source: "ameba", code: rule)
        end
        result[path] = diags unless diags.empty?
      end
      result
    rescue JSON::ParseException
      result || {} of String => Array(LSP::Diagnostic)
    end

    private def can_typecheck? : Bool
      cmd = @crystal_command
      root = @workspace_root
      return false unless cmd && root
      # Wait until project CRYSTAL_PATH env is supplied for Garnet/shard projects.
      if @crystal_entry || File.file?(File.join(root, "garnet.project.json")) || File.file?(File.join(root, "shard.yml"))
        return !@crystal_env.nil?
      end
      true
    end

    private def direct_typecheck_file?(norm_path : String) : Bool
      return false unless File.extname(norm_path).downcase == ".cr"
      return true if @crystal_entry.try { |e| File.expand_path(e, @workspace_root) == norm_path }
      return true if norm_path.ends_with?("_spec.cr")
      return true if File.basename(norm_path) == "editor.cr"
      @crystal_entry.nil?
    end

    private def resolve_typecheck_target(active_path : String?, root : String) : String?
      if active = active_path
        norm = File.expand_path(active)
        if direct_typecheck_file?(norm) && CodeLinter.in_project?(norm, root) && File.file?(norm)
          return norm
        end
      end
      if entry = @crystal_entry
        resolved = File.expand_path(entry, root)
        return resolved if File.file?(resolved)
      end
      if active = active_path
        norm = File.expand_path(active)
        return norm if File.extname(norm).downcase == ".cr" && CodeLinter.in_project?(norm, root) && File.file?(norm)
      end
      nil
    end

    private def discover_ameba(root : String?) : String?
      if env_cmd = ENV["GARNET_AMEBA"]?.presence
        return env_cmd if File::Info.executable?(env_cmd) || Process.find_executable(env_cmd)
      end
      if root
        local = File.join(root, "bin", "ameba")
        return local if File::Info.executable?(local)
      end
      Process.find_executable("ameba")
    end

    private def discover_crystal : String?
      if env_cmd = ENV["GARNET_CRYSTAL"]?.presence
        return env_cmd if File::Info.executable?(env_cmd) || Process.find_executable(env_cmd)
      end
      Process.find_executable("crystal")
    end

    private def lint_unsaved_crystal(cmd : String, root : String, target_path : String, content : String) : Hash(String, Array(LSP::Diagnostic))
      tmp = File.tempfile("garnet-lint-", ".cr") do |file|
        file.print(content)
      end
      begin
        run_ameba(cmd, root, [tmp.path], target_path)
      ensure
        tmp.delete rescue nil
      end
    end

    private def run_ameba(cmd : String, root : String, targets : Array(String), override_path : String?) : Hash(String, Array(LSP::Diagnostic))
      args = ["--format", "json"]
      config_path = File.join(root, ".ameba.yml")
      if File.file?(config_path)
        args << "--config" << config_path
      end
      # When linting a single file (including a temp buffer), pass it explicitly.
      unless targets.size == 1 && targets.first == root
        args.concat(targets)
      end
      output = IO::Memory.new
      Process.run(cmd, args, chdir: root, output: output, error: Process::Redirect::Close)
      CodeLinter.parse_ameba_json(output.to_s, root, override_path: override_path)
    end

    private def run_crystal_check(cmd : String, root : String, target : String, flags : Array(String),
                                  env : Hash(String, String)?, stdin_text : String?,
                                  gen : UInt64) : Hash(String, Array(LSP::Diagnostic))?
      args = ["build", "--no-codegen", "-f", "json"]
      if stdin_text
        args << "--stdin-filename" << target
      else
        args << target
      end
      args.concat(flags)

      stdout_r, stdout_w = IO.pipe
      stderr_r, stderr_w = IO.pipe
      stdin_r : IO::FileDescriptor? = nil
      stdin_w : IO::FileDescriptor? = nil
      if stdin_text
        stdin_r, stdin_w = IO.pipe
      end

      proc = Process.new(
        cmd, args,
        env: env,
        chdir: root,
        input: stdin_r || Process::Redirect::Close,
        output: stdout_w,
        error: stderr_w
      )
      stdout_w.close
      stderr_w.close
      stdin_r.try &.close

      @proc_lock.synchronize { @active_crystal_process = proc }

      if text = stdin_text
        if sw = stdin_w
          ::spawn do
            begin
              sw.print(text)
            rescue
              nil
            ensure
              sw.close rescue nil
            end
          end
        end
      end

      out_ch = Channel(String).new(1)
      err_ch = Channel(String).new(1)
      ::spawn { out_ch.send(stdout_r.gets_to_end) rescue out_ch.send("") }
      ::spawn { err_ch.send(stderr_r.gets_to_end) rescue err_ch.send("") }

      status = proc.wait
      out_str = out_ch.receive
      err_str = err_ch.receive
      stdout_r.close rescue nil
      stderr_r.close rescue nil

      @proc_lock.synchronize do
        @active_crystal_process = nil if @active_crystal_process.same?(proc)
      end

      # Discard stale/canceled runs.
      return nil if gen != @crystal_generation
      return {} of String => Array(LSP::Diagnostic) if status.success?

      combined = err_str.presence || out_str
      CodeLinter.parse_crystal_json(combined, root)
    end

    private def push_completed(job : CompletedJob) : Nil
      @lock.synchronize { @completed << job }
      @has_completed.set(true)
    end

    private def drain_completed : Nil
      return unless @has_completed.get
      jobs = @lock.synchronize do
        taken = @completed.dup
        @completed.clear
        @has_completed.set(false)
        taken
      end
      return if jobs.empty?
      changed = false
      jobs.each do |job|
        next unless @enabled
        case job.kind
        in .ameba_file?
          if target = job.target_path
            next_list = job.diagnostics[target]? || [] of LSP::Diagnostic
            if (@ameba_diagnostics[target]? || [] of LSP::Diagnostic) != next_list
              if next_list.empty?
                @ameba_diagnostics.delete(target)
              else
                @ameba_diagnostics[target] = next_list
              end
              changed = true
            end
          end
        in .ameba_workspace?
          if job.diagnostics != @ameba_diagnostics
            @ameba_diagnostics = job.diagnostics
            changed = true
          end
        in .crystal_typecheck?
          next if job.generation < @crystal_generation
          if job.diagnostics != @crystal_diagnostics
            @crystal_diagnostics = job.diagnostics
            changed = true
          end
        end
      end
      rebuild_merged_diagnostics if changed
    end

    private def set_json_diagnostics(path : String, list : Array(LSP::Diagnostic)) : Nil
      return if (@json_diagnostics[path]? || [] of LSP::Diagnostic) == list
      if list.empty?
        @json_diagnostics.delete(path)
      else
        @json_diagnostics[path] = list
      end
      rebuild_merged_diagnostics
    end

    private def rebuild_merged_diagnostics : Nil
      merged = {} of String => Array(LSP::Diagnostic)
      [@crystal_diagnostics, @ameba_diagnostics, @json_diagnostics].each do |bucket|
        bucket.each do |path, list|
          next if list.empty?
          next unless CodeLinter.in_project?(path, @workspace_root)
          target = merged[path] ||= [] of LSP::Diagnostic
          list.each do |diag|
            dup = target.any? do |existing|
              existing.range.start.line == diag.range.start.line &&
                existing.message == diag.message
            end
            target << diag unless dup
          end
        end
      end
      if merged != @diagnostics
        @diagnostics = merged
        @revision &+= 1
      end
    end
  end
end
