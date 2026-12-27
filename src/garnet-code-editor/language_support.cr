module Garnet::CodeEditor
  # Binds an `LSP::Client` to the files of a `CodePane` whose extensions it
  # serves, remembering which document revisions were sent.
  class LanguageBinding
    getter client : LSP::Client
    getter extensions : Array(String)
    getter language_id : String
    # Per URI: the buffer revision last sent and when.
    getter synced = {} of String => Tuple(UInt64, Time::Instant)

    def initialize(@client : LSP::Client, extensions : Enumerable(String), @language_id : String)
      @extensions = extensions.map(&.downcase).to_a
    end

    # Whether this binding serves *path*.
    def handles?(path : String) : Bool
      @extensions.includes?(File.extname(path).downcase)
    end
  end

  # Language-server and debugger integration for `CodePane`.
  #
  # A host attaches clients per file kind, assigns a debug session, and calls
  # `#poll` once per frame; the pane keeps documents in sync, draws
  # diagnostics, answers hover, go-to-definition and completion through the
  # editor, and follows the debugger's current line.
  class CodePane
    # How long typing pauses before a `didChange` goes out.
    CHANGE_DELAY = 150.milliseconds

    # Embedded editors can route definitions without replacing their draft.
    property on_definition : Proc(LSP::Location, LSP::PositionEncoding, Nil)?
    @build_diagnostics : Tuple(CodeBuffer, UInt64, Array(EditorDiagnostic))?

    # Keep host compiler errors alongside live language server diagnostics
    # only as long as the source they refer to is current.
    def build_diagnostics=(items : Array(EditorDiagnostic))
      buffer = active_buffer || return
      @build_diagnostics = {buffer, buffer.revision, items}
      @diagnostics_key = nil
      apply_diagnostics
    end

    getter language_bindings = [] of LanguageBinding
    getter debug_session : DAP::Session? = nil
    getter linter : CodeLinter { CodeLinter.new(@editor.autocomplete.workspace_root) }

    @pending_saves = Set(String).new
    @diagnostics_key : Tuple(UInt64, UInt64, UInt64)? = nil
    @debug_key : Tuple(Int32, Int32)? = nil
    @all_diagnostics_key : UInt64? = nil
    @all_diagnostics_cache = {} of String => Array(LSP::Diagnostic)
    @diagnostic_counts_cache = {0, 0}

    # Serves files with *extensions* through *client* (for example
    # crystalline for `.cr`). Open buffers are sent on the next `#poll`.
    def attach_language_client(client : LSP::Client, extensions : Enumerable(String) = [".cr"],
                               language_id : String = "crystal") : LanguageBinding
      binding = LanguageBinding.new(client, extensions, language_id)
      @language_bindings << binding
      @diagnostics_key = nil
      binding
    end

    # Stops serving files through *client*, closing its documents. The client
    # itself keeps running; call `LSP::Client#shutdown` to stop it.
    def detach_language_client(client : LSP::Client) : Nil
      @language_bindings.reject! do |binding|
        next false unless binding.client.same?(client)
        binding.synced.each_key { |uri| client.did_close(uri) }
        true
      end
      @diagnostics_key = nil
      apply_diagnostics
    end

    # The binding serving *path*, if any.
    def language_binding_for(path : String) : LanguageBinding?
      @language_bindings.find(&.handles?(path))
    end

    # The client serving *path*, if any.
    def language_client_for(path : String) : LSP::Client?
      language_binding_for(path).try(&.client)
    end

    # Combined revision across every attached LSP client, the linter, and
    # diagnostic visibility settings.
    def diagnostics_revision : UInt64
      h = 14695981039346656037_u64
      h = (h ^ (@editor.diagnostics_enabled? ? 1_u64 : 0_u64)) &* 1099511628211_u64
      h = (h ^ linter.revision) &* 1099511628211_u64
      h = (h ^ (linter.enabled? ? 1_u64 : 0_u64)) &* 1099511628211_u64
      @language_bindings.each do |binding|
        h = (h ^ binding.client.object_id) &* 1099511628211_u64
        h = (h ^ binding.client.diagnostics_revision) &* 1099511628211_u64
      end
      h
    end

    # All diagnostics across the workspace (LSP + linter), keyed by expanded
    # file path. Excludes external files outside the project root (such as
    # Crystal stdlib, `lib/`, or `.garnet/`).
    def all_diagnostics : Hash(String, Array(LSP::Diagnostic))
      rev = diagnostics_revision
      return @all_diagnostics_cache if @all_diagnostics_key == rev
      @all_diagnostics_key = rev
      root = @editor.autocomplete.workspace_root || linter.workspace_root
      merged = {} of String => Array(LSP::Diagnostic)
      @language_bindings.each do |binding|
        client = binding.client
        client.diagnostic_uris.each do |uri|
          path = LSP.path_for(uri) || next
          norm = File.expand_path(path)
          next unless CodeLinter.in_project?(norm, root)
          list = client.diagnostics(uri)
          next if list.empty?
          target = merged[norm] ||= [] of LSP::Diagnostic
          target.concat(list)
        end
      end
      merge_linter_diagnostics(merged, root) if linter.enabled?
      errors = 0
      warnings = 0
      merged.each_value do |list|
        list.sort_by! { |diag| {diag.severity.value, diag.range.start.line, diag.range.start.character} }
        list.each do |diag|
          if diag.severity.error?
            errors += 1
          elsif diag.severity.warning?
            warnings += 1
          end
        end
      end
      @all_diagnostics_cache = merged
      @diagnostic_counts_cache = {errors, warnings}
      @all_diagnostics_cache
    end

    private def merge_linter_diagnostics(merged : Hash(String, Array(LSP::Diagnostic)), root : String?) : Nil
      linter.diagnostics.each do |path, list|
        next if list.empty?
        norm = File.expand_path(path)
        next unless CodeLinter.in_project?(norm, root)
        target = merged[norm] ||= [] of LSP::Diagnostic
        list.each do |diag|
          dup = target.any? do |existing|
            existing.range.start.line == diag.range.start.line &&
              existing.message == diag.message
          end
          target << diag unless dup
        end
      end
    end

    # Workspace-wide `{errors, warnings}` counts from LSP and linter.
    def diagnostic_counts : Tuple(Int32, Int32)
      all_diagnostics
      @diagnostic_counts_cache
    end

    # Diagnostics reported for *path* (LSP + linter).
    def diagnostics_for(path : String) : Array(LSP::Diagnostic)
      all_diagnostics[File.expand_path(path)]? || [] of LSP::Diagnostic
    end

    # Triggers a prioritized lint and Crystal type-check pass (active file first).
    def run_linter : Nil
      return unless linter.enabled?
      linter.run_prioritized(active_buffer, buffers)
    end

    # Follows *session*: `#poll` polls it, opens the file where it stops and
    # highlights the execution line. The session sends `#breakpoints`.
    def debug_session=(session : DAP::Session?) : DAP::Session?
      @debug_session = session
      @debug_key = nil
      @editor.execution_line = nil
      session
    end

    # Starts the debug adapter (default `lldb-dap`), attaches to process
    # *pid* with this pane's breakpoints and follows the session.
    def attach_debugger(pid : Int64, adapter : String? = nil, args : Enumerable(String) = [] of String) : DAP::Session
      @debug_session.try(&.disconnect) unless @debug_session.try(&.ended?)
      session = DAP::Session.spawn(adapter, args, breakpoints: @breakpoints)
      session.attach(pid)
      self.debug_session = session
    end

    # Detaches the debugger, leaving the debuggee running.
    def detach_debugger : Nil
      @debug_session.try(&.disconnect)
      self.debug_session = nil
    end

    # Runs language, linter, and debugger work. Call once per frame.
    def poll(now : Time::Instant = Time.instant) : Nil
      poll_languages(now)
      linter.poll(buffers, active_buffer, @pending_saves, now)
      @pending_saves.clear
      apply_diagnostics
      service_editor_requests
      poll_debugger
      sync_status_controls
    end

    # Single-document hosts have their own save, build and debug lifecycle.
    def poll_language_tools(now : Time::Instant = Time.instant) : Nil
      poll_languages(now)
      @pending_saves.clear
      apply_diagnostics
      service_editor_requests
    end

    private def poll_languages(now) : Nil
      @language_bindings.each do |binding|
        binding.client.poll
        sync_documents(binding, now)
      end
    end

    # Queues `didSave` for *buffer* on the next `#poll`.
    protected def record_save(buffer : CodeBuffer) : Nil
      buffer.path.try { |path| @pending_saves << File.expand_path(path) }
    end

    private def sync_documents(binding : LanguageBinding, now : Time::Instant) : Nil
      client = binding.client
      return if client.exited?
      open = {} of String => CodeBuffer
      buffers.each do |buf|
        path = buf.path
        open[LSP.uri_for(path)] = buf if path && binding.handles?(path)
      end
      open.each { |uri, buf| sync_document(binding, uri, buf, now) }
      (binding.synced.keys - open.keys).each do |uri|
        client.did_close(uri)
        binding.synced.delete(uri)
      end
    end

    private def sync_document(binding : LanguageBinding, uri : String, buf : CodeBuffer, now : Time::Instant) : Nil
      client = binding.client
      saved = buf.path.try { |path| @pending_saves.includes?(File.expand_path(path)) } || false
      if sent = binding.synced[uri]?
        revision, at = sent
        if revision != buf.revision && (saved || now - at >= CHANGE_DELAY)
          client.did_change(uri, buf.text)
          binding.synced[uri] = {buf.revision, now}
        end
      else
        client.did_open(uri, binding.language_id, buf.text)
        binding.synced[uri] = {buf.revision, now}
      end
      client.did_save(uri, buf.text) if saved
    end

    private def apply_diagnostics : Nil
      buf = active_buffer
      path = buf.try(&.path)
      binding = path.try { |file| language_binding_for(file) }
      @editor.remote_completion = binding.try(&.client.ready?) || false
      unless buf && path
        @editor.diagnostics = [] of EditorDiagnostic unless @editor.diagnostics.empty?
        @diagnostics_key = nil
        return
      end
      rev = diagnostics_revision
      key = {rev, buf.revision, buf.object_id}
      return if key == @diagnostics_key
      @diagnostics_key = key
      encoding = binding.try(&.client.position_encoding) || LSP::PositionEncoding::Utf16
      items = diagnostics_for(path).map do |diag|
        start = LSP::Positions.to_byte(buf, diag.range.start, encoding)
        finish = LSP::Positions.to_byte(buf, diag.range.finish, encoding)
        EditorDiagnostic.new(start, {finish, start}.max, buf.point_for_byte(start).row,
          diag.severity, diag.message, diag.source)
      end
      if (build = @build_diagnostics) && build[0].same?(buf) && build[1] == buf.revision
        items.concat(build[2])
      end
      @editor.diagnostics = items
    end

    private def service_editor_requests : Nil
      definition = @editor.take_definition_request
      hover = @editor.take_hover_request
      completion = @editor.take_completion_request
      return unless definition || hover || completion
      buf = active_buffer || return
      path = buf.path || return
      binding = language_binding_for(path) || return
      client = binding.client
      return unless client.ready?
      uri = LSP.uri_for(path)
      # A request may arrive within CHANGE_DELAY. Positions must describe
      # the very same revision the server sees.
      revision = buf.revision
      if binding.synced[uri]?.try(&.[0]) != revision
        client.did_change(uri, buf.text)
        binding.synced[uri] = {revision, Time.instant}
      end
      dispatch_requests(client, uri, buf, revision, definition, hover, completion)
    end

    private def dispatch_requests(client, uri, buf, revision, definition, hover, completion)
      encoding = client.position_encoding
      if offset = definition
        client.definition(uri, LSP::Positions.to_lsp(buf, offset, encoding)) do |locations|
          next unless active_buffer.same?(buf) && buf.revision == revision
          if location = locations.first?
            if handler = @on_definition
              handler.call(location, encoding)
            else
              jump_to(location)
            end
          end
        end
      end
      if offset = hover
        client.hover(uri, LSP::Positions.to_lsp(buf, offset, encoding)) do |info|
          @editor.show_hover(offset, info.try(&.text)) if active_buffer.same?(buf) && buf.revision == revision
        end
      end
      if request = completion
        position = LSP::Positions.to_lsp(request.buffer, request.cursor, encoding)
        client.completion(uri, position) do |entries|
          @editor.merge_completion(request, entries.map(&.to_item)) if buf.revision == revision
        end
      end
    end

    # Opens *location*'s file and moves the cursor to its start.
    private def jump_to(location : LSP::Location?) : Nil
      return unless location
      path = location.path
      return unless path && File.file?(path)
      tab = open_file(path)
      return unless tab.is_a?(CodeBuffer)
      encoding = language_client_for(path).try(&.position_encoding) || LSP::PositionEncoding::Utf16
      reveal(tab, LSP::Positions.to_byte(tab, location.range.start, encoding))
    end

    # Opens *path* and moves the cursor to one-based *line* and *column*.
    # Returns the buffer, or `nil` when the file cannot be opened as text.
    def reveal_line(path : String, line : Int32, column : Int32 = 1) : CodeBuffer?
      # Adapters report pseudo-paths (such as "/usr/lib/dyld`start") for
      # frames without source.
      return unless File.file?(path)
      tab = open_file(path)
      return unless tab.is_a?(CodeBuffer)
      row = (line - 1).clamp(0, tab.line_count - 1)
      sb = tab.line_start(row)
      eb = tab.line_end(row)
      offset = sb
      target_col = {column - 1, 0}.max
      if target_col > 0
        col = 0
        tab.line_text(row).each_char do |char|
          break if col >= target_col
          offset += char.bytesize
          col += 1
        end
      end
      reveal(tab, offset.clamp(sb, eb))
      tab
    end

    private def reveal(buf : CodeBuffer, offset : Int32) : Nil
      buf.set_cursor(offset)
      @editor.ensure_cursor_visible
      @editor.sync_status
    end

    private def poll_debugger : Nil
      session = @debug_session
      unless session
        @editor.execution_line = nil
        return
      end
      session.poll
      location = session.stopped_location
      key = {session.stop_count, session.selected_frame}
      if location && key != @debug_key
        @debug_key = key
        reveal_line(location[0], location[1])
      end
      active = active_path.try { |path| File.expand_path(path) }
      @editor.execution_line = if location && active == File.expand_path(location[0])
                                 location[1] - 1
                               end
    end
  end
end
