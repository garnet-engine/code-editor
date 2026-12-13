module Garnet::CodeEditor::DAP
  # The adapter command for macOS's LLDB: `xcrun -f lldb-dap`, then
  # `lldb-dap` or `lldb-vscode` on `PATH`. Returns `nil` when none exists.
  def self.find_lldb_dap : String?
    if xcrun = Process.find_executable("xcrun")
      output = IO::Memory.new
      status = Process.run(xcrun, ["-f", "lldb-dap"], output: output, error: Process::Redirect::Close)
      path = output.to_s.strip
      return path if status.success? && !path.empty? && File::Info.executable?(path)
    end
    Process.find_executable("lldb-dap") || Process.find_executable("lldb-vscode")
  rescue IO::Error | File::Error
    nil
  end

  # A debugging session with one debug adapter (typically `lldb-dap`).
  #
  # The session drives the protocol's handshake on its own: `initialize`
  # goes out on creation, `#attach`/`#launch` follow once the adapter
  # answers, and when the adapter sends `initialized` the session sends the
  # breakpoints from its `BreakpointStore` and `configurationDone`. On every
  # stop it fetches the stack, the top frame's scopes and the first scope's
  # variables.
  #
  # It is pull-based: call `#poll` once per frame; read `#state`, `#frames`,
  # `#scopes` and `#variables`, and compare `#revision` (anything changed)
  # or `#stop_count` (a new stop) with values seen earlier.
  #
  # ```
  # session = DAP::Session.spawn(breakpoints: pane.breakpoints)
  # session.attach(game_pid)
  # loop do
  #   session.poll
  #   if session.stopped?
  #     puts session.stopped_location
  #   end
  # end
  # ```
  class Session
    # Where the session is.
    enum State
      # `initialize` sent; waiting for the adapter.
      Initializing
      # Attach or launch sent; breakpoints are being configured.
      Configuring
      # The debuggee runs.
      Running
      # The debuggee is stopped (breakpoint, step, pause or exception).
      Stopped
      # Disconnect sent. Waiting for the reply or for the transport to close.
      Disconnecting
      # The debuggee exited, the session was terminated, or the adapter died.
      Ended
    end

    # Output lines kept from `output` events.
    OUTPUT_LIMIT = 500

    getter endpoint : Endpoint
    getter state : State = State::Initializing
    getter breakpoints : BreakpointStore
    getter capabilities : JSON::Any = JSON::Any.new(nil)
    getter revision : UInt64 = 0_u64
    getter stop_count : Int32 = 0
    getter stop_reason : String? = nil
    getter stop_description : String? = nil
    getter thread_id : Int64? = nil
    getter threads = [] of ThreadInfo
    getter frames = [] of StackFrame
    getter selected_frame : Int32 = 0
    getter scopes = [] of Scope
    getter output = Deque(OutputLine).new
    getter exit_code : Int32? = nil
    # Why the session failed, when it did.
    getter failure : String? = nil

    @variables = {} of Int64 => Array(Variable)
    @variable_requests = Set(Int64).new
    @verified = {} of String => Array(Breakpoint)
    @sent_revision = 0_u64
    @configured = false
    @initialized = false
    @start_request : Tuple(String, JSON::Any)? = nil

    # Starts the adapter *command* (default: `DAP.find_lldb_dap`) and opens a
    # session. Raises `ArgumentError` when no adapter is found.
    def self.spawn(command : String? = nil, args : Enumerable(String) = [] of String, *,
                   breakpoints : BreakpointStore = BreakpointStore.new,
                   env : Process::Env = nil, adapter_id : String = "lldb-dap") : Session
      path = command || DAP.find_lldb_dap || raise ArgumentError.new("No debug adapter found (lldb-dap)")
      new(RPC::Connection.spawn(path, args, env: env, name: File.basename(path)),
        breakpoints: breakpoints, adapter_id: adapter_id)
    end

    # Opens a session over *connection* and sends `initialize`.
    def initialize(connection : RPC::Connection, *, @breakpoints : BreakpointStore = BreakpointStore.new,
                   adapter_id : String = "lldb-dap")
      @endpoint = Endpoint.new(connection)
      @endpoint.handle("runInTerminal") { |_args| nil }
      @endpoint.handle("startDebugging") { |_args| nil }
      @endpoint.request("initialize", {
        clientID:                     "garnet",
        clientName:                   "Garnet Editor",
        adapterID:                    adapter_id,
        pathFormat:                   "path",
        linesStartAt1:                true,
        columnsStartAt1:              true,
        supportsVariableType:         true,
        supportsRunInTerminalRequest: false,
      }, timeout: 15.seconds) { |res| finish_initialize(res) }
    end

    # Attaches to the running process *pid*. *extra* adds adapter-specific
    # arguments.
    def attach(pid : Int64, extra : Hash(String, JSON::Any) = {} of String => JSON::Any) : Nil
      args = extra.dup
      args["pid"] = JSON::Any.new(pid)
      start("attach", JSON::Any.new(args))
    end

    # Launches *program* under the debugger.
    def launch(program : String, args : Array(String) = [] of String, *, cwd : String? = nil,
               env : Hash(String, String) = {} of String => String, stop_on_entry : Bool = false,
               extra : Hash(String, JSON::Any) = {} of String => JSON::Any) : Nil
      arguments = extra.dup
      arguments["program"] = JSON::Any.new(program)
      arguments["args"] = JSON::Any.new(args.map { |arg| JSON::Any.new(arg) })
      arguments["cwd"] = JSON::Any.new(cwd) if cwd
      arguments["env"] = JSON::Any.new(env.map { |key, value| JSON::Any.new("#{key}=#{value}") }) unless env.empty?
      arguments["stopOnEntry"] = JSON::Any.new(stop_on_entry)
      start("launch", JSON::Any.new(arguments))
    end

    # Whether the debuggee is stopped.
    def stopped? : Bool
      @state.stopped?
    end

    # Whether the debuggee is running.
    def running? : Bool
      @state.running?
    end

    # Whether the session is over.
    def ended? : Bool
      @state.ended?
    end

    # Breakpoints for *path* as the adapter resolved them.
    def verified_breakpoints(path : String) : Array(Breakpoint)
      @verified[File.expand_path(path)]? || [] of Breakpoint
    end

    # The selected frame's file and one-based line, when it has a source.
    def stopped_location : Tuple(String, Int32)?
      return unless stopped?
      frame = @frames[@selected_frame]?
      return unless frame
      path = frame.path
      return unless path && frame.line > 0
      {path, frame.line}
    end

    # Children of *reference* (a scope or variable), or `nil` until they
    # arrive; the first call requests them.
    def variables(reference : Int64) : Array(Variable)?
      if list = @variables[reference]?
        return list
      end
      request_variables(reference)
      nil
    end

    # Selects frame *index* and fetches its scopes.
    def select_frame(index : Int32) : Nil
      frame = @frames[index]?
      return unless frame
      @selected_frame = index
      @scopes = [] of Scope
      bump
      fetch_scopes(frame)
    end

    # Resumes the stopped thread (`continue`).
    def resume : Nil
      step_command("continue")
    end

    # Steps over the current line (`next`).
    def step_over : Nil
      step_command("next")
    end

    # Steps into the call on the current line.
    def step_in : Nil
      step_command("stepIn")
    end

    # Runs until the current function returns.
    def step_out : Nil
      step_command("stepOut")
    end

    # Interrupts the running debuggee.
    def pause : Nil
      return unless running?
      id = @thread_id || @threads.first?.try(&.id)
      if id
        @endpoint.request("pause", {threadId: id})
      else
        @endpoint.request("threads") do |res|
          next if closing?
          read_threads(res)
          @threads.first?.try { |thread| @endpoint.request("pause", {threadId: thread.id}) }
        end
      end
    end

    # Ends the session: detaches (or with *terminate_debuggee*, kills the
    # debuggee), then closes the adapter.
    def disconnect(terminate_debuggee : Bool = false) : Nil
      return if closing?
      @state = State::Disconnecting
      clear_stack
      bump
      @endpoint.request("disconnect", {terminateDebuggee: terminate_debuggee}, timeout: 3.seconds) do |_res|
        finish(nil)
      end
    end

    # Handles everything the adapter sent and sends breakpoint changes.
    # Returns the events received this call. Call once per frame.
    def poll : Array(Event)
      events = @endpoint.poll
      events.each { |event| handle_event(event) }
      sync_breakpoints if !closing? && @configured && @breakpoints.revision != @sent_revision
      if !ended? && !@endpoint.alive?
        reason = @endpoint.connection.error || "Debug adapter exited" unless @state.disconnecting?
        finish(reason)
      end
      events
    end

    private def closing? : Bool
      @state.disconnecting? || ended?
    end

    private def start(command : String, arguments : JSON::Any) : Nil
      return if closing?
      if @initialized
        send_start(command, arguments)
      else
        @start_request = {command, arguments}
      end
    end

    private def send_start(command : String, arguments : JSON::Any) : Nil
      @state = State::Configuring
      bump
      @endpoint.request(command, arguments) do |res|
        next if closing?
        if res.success?
          @state = State::Running if @state.configuring?
          @endpoint.request("threads") { |threads| read_threads(threads) }
        else
          finish("#{command} failed: #{res.message || "unknown error"}")
        end
        bump
      end
    end

    private def finish_initialize(res : Response) : Nil
      return if closing?
      unless res.success?
        finish("initialize failed: #{res.message || "unknown error"}")
        return
      end
      @capabilities = res.body
      @initialized = true
      if pending = @start_request
        @start_request = nil
        send_start(*pending)
      end
    end

    private def finish(reason : String?) : Nil
      @failure ||= reason
      @state = State::Ended
      clear_stack
      @endpoint.connection.close
      bump
    end

    private def handle_event(event : Event) : Nil
      # A final exit code or console message may arrive during shutdown, but
      # an older stop must never issue another request after disconnect.
      return if closing? && event.event != "output" && event.event != "exited"
      case event.event
      when "initialized" then configure
      when "stopped"     then handle_stopped(event.body)
      when "continued"   then handle_continued(event.body)
      when "exited"
        @exit_code = RPC.get(event.body, "exitCode").try(&.as_i?)
        bump
      when "terminated" then handle_terminated
      when "output"     then append_output(event.body)
      when "thread"     then @endpoint.request("threads") { |res| read_threads(res) }
      end
    end

    private def handle_terminated : Nil
      return if ended?
      @state = State::Ended
      clear_stack
      bump
      @endpoint.request("disconnect", {terminateDebuggee: false}, timeout: 3.seconds) { |_res| finish(nil) }
    end

    private def configure : Nil
      @breakpoints.paths.each { |path| send_breakpoints(path) }
      @sent_revision = @breakpoints.revision
      @endpoint.request("setExceptionBreakpoints", {filters: [] of String})
      @endpoint.request("configurationDone")
      @configured = true
    end

    private def sync_breakpoints : Nil
      @breakpoints.changed_since(@sent_revision).each { |path| send_breakpoints(path) }
      @sent_revision = @breakpoints.revision
    end

    private def send_breakpoints(path : String) : Nil
      lines = @breakpoints.lines(path)
      columns = Session.statement_columns(path, lines)
      args = {
        source:      {path: path, name: File.basename(path)},
        breakpoints: lines.map_with_index { |line, index| columns[index].try { |column| {line: line, column: column} } || {line: line} },
        lines:       lines,
      }
      @endpoint.request("setBreakpoints", args) do |res|
        list = RPC.get(res.body, "breakpoints").try(&.as_a?) || [] of JSON::Any
        @verified[path] = list.each_with_index.map { |(item, index)| Breakpoint.from_json(item, lines[index]? || 0) }.to_a
        bump
      end
    end

    # The column of the first non-blank character of each of *lines* in the
    # file at *path* (one-based), or `nil` for a blank, missing or unreadable
    # line.
    #
    # A breakpoint goes to the line's first address otherwise. In Crystal debug
    # builds that address is often a branch that never runs, such as the
    # overflow raise of `x += 1`. With the statement's column, lldb picks the
    # code that does run.
    def self.statement_columns(path : String, lines : Array(Int32)) : Array(Int32?)
      text = File.read_lines(path)
      lines.map do |line|
        source = text[line - 1]? if line > 0
        source.try { |value| value.index(/\S/).try(&.+(1)) }
      end
    rescue IO::Error | File::Error
      Array(Int32?).new(lines.size, nil)
    end

    private def handle_stopped(body : JSON::Any) : Nil
      @state = State::Stopped
      @stop_count += 1
      @stop_reason = RPC.get(body, "reason").try(&.as_s?)
      @stop_description = RPC.get(body, "description").try(&.as_s?) || RPC.get(body, "text").try(&.as_s?)
      @thread_id = RPC.get(body, "threadId").try(&.as_i64?) || @thread_id || @threads.first?.try(&.id)
      clear_stack
      bump
      fetch_stack
    end

    private def handle_continued(body : JSON::Any) : Nil
      return if ended?
      @state = State::Running
      @thread_id = RPC.get(body, "threadId").try(&.as_i64?) || @thread_id
      clear_stack
      bump
    end

    private def clear_stack : Nil
      @frames = [] of StackFrame
      @scopes = [] of Scope
      @selected_frame = 0
      @variables.clear
      @variable_requests.clear
    end

    private def fetch_stack : Nil
      id = @thread_id
      unless id
        @endpoint.request("threads") do |res|
          next if closing?
          read_threads(res)
          if first = @threads.first?
            @thread_id = first.id
            fetch_stack
          end
        end
        return
      end
      stop = @stop_count
      @endpoint.request("stackTrace", {threadId: id, startFrame: 0, levels: 64}) do |res|
        next unless stop == @stop_count && stopped?
        list = RPC.get(res.body, "stackFrames").try(&.as_a?) || [] of JSON::Any
        @frames = list.compact_map { |item| StackFrame.from_json(item) }
        bump
        @frames.first?.try { |frame| fetch_scopes(frame) }
      end
    end

    private def fetch_scopes(frame : StackFrame) : Nil
      stop = @stop_count
      @endpoint.request("scopes", {frameId: frame.id}) do |res|
        next unless stop == @stop_count && stopped? && @frames[@selected_frame]?.try(&.id) == frame.id
        list = RPC.get(res.body, "scopes").try(&.as_a?) || [] of JSON::Any
        @scopes = list.compact_map { |item| Scope.from_json(item) }
        bump
        @scopes.find { |scope| !scope.expensive }.try { |scope| request_variables(scope.variables_reference) }
      end
    end

    private def request_variables(reference : Int64) : Nil
      return if reference <= 0 || !stopped? || !@variable_requests.add?(reference)
      stop = @stop_count
      @endpoint.request("variables", {variablesReference: reference}) do |res|
        next unless stop == @stop_count && stopped?
        list = RPC.get(res.body, "variables").try(&.as_a?) || [] of JSON::Any
        @variables[reference] = list.compact_map { |item| Variable.from_json(item) }
        bump
      end
    end

    private def read_threads(res : Response) : Nil
      list = RPC.get(res.body, "threads").try(&.as_a?) || [] of JSON::Any
      @threads = list.compact_map do |item|
        id = RPC.get(item, "id").try(&.as_i64?)
        ThreadInfo.new(id, RPC.get(item, "name").try(&.as_s?) || "Thread #{id}") if id
      end
      bump
    end

    private def step_command(command : String) : Nil
      id = @thread_id
      return unless stopped? && id
      stop = @stop_count
      @endpoint.request(command, {threadId: id}) do |res|
        # A refused step leaves the thread where it was.
        if !res.success? && stop == @stop_count && running?
          @state = State::Stopped
          bump
          fetch_stack
        end
      end
      # Steps resume the thread; the adapter reports the next stop.
      @state = State::Running
      clear_stack
      bump
    end

    private def append_output(body : JSON::Any) : Nil
      text = RPC.get(body, "output").try(&.as_s?)
      return unless text
      @output << OutputLine.new(RPC.get(body, "category").try(&.as_s?) || "console", text)
      @output.shift if @output.size > OUTPUT_LIMIT
      bump
    end

    private def bump : Nil
      @revision += 1
    end
  end
end
