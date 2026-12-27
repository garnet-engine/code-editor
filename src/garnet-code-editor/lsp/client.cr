module Garnet::CodeEditor::LSP
  # A generic Language Server Protocol client over a child process's stdio.
  #
  # The client initializes the server as soon as it is created, queues
  # document notifications until the server is ready, stores
  # `textDocument/publishDiagnostics` per URI, and answers the requests
  # servers commonly send to clients. Like every protocol object in this
  # shard it is pull-based: call `#poll` once per frame, then read
  # `#diagnostics` (compare `#diagnostics_revision` to skip unchanged
  # frames) and the futures returned by `#hover`, `#definition` and
  # `#completion`.
  #
  # ```
  # env = {"CRYSTAL_PATH" => garnet_crystal_path}
  # client = LSP::Client.spawn("crystalline", root_path: project_dir, env: env)
  # client.did_open(LSP.uri_for(file), "crystal", File.read(file))
  # loop do
  #   client.poll
  #   client.diagnostics(LSP.uri_for(file)).each { |d| puts d.message }
  # end
  # ```
  class Client
    # Where the client is in the server's lifecycle.
    enum State
      # `initialize` has been sent; document notifications are queued.
      Starting
      # The server answered `initialize`; requests flow.
      Ready
      # `shutdown` has been sent.
      ShuttingDown
      # The server exited, failed to start, or was shut down.
      Exited
    end

    # Messages kept from `window/logMessage` and `window/showMessage`.
    MESSAGE_LIMIT = 200

    getter rpc : RPC::Endpoint
    getter state : State = State::Starting
    # Explicit section values for workspace/configuration. Unknown sections
    # receive null, even when another server has the same workspace root.
    getter configuration = {} of String => JSON::Any
    getter root_uri : String
    getter server_capabilities : JSON::Any = JSON::Any.new(nil)
    getter position_encoding : PositionEncoding = PositionEncoding::Utf16
    getter diagnostics_revision : UInt64 = 0_u64
    getter messages = Deque(LogMessage).new
    # Why the server stopped, when it did not shut down cleanly.
    getter failure : String? = nil

    @diagnostics = {} of String => Array(Diagnostic)
    @versions = {} of String => Int32
    @queued = [] of Proc(Nil)
    @document_ends = {} of String => Position

    # Starts *command* and connects a client rooted at *root_path*. *env*
    # entries extend the inherited environment, so a host passes the
    # project's `CRYSTAL_PATH` from `garnet env` here. Raises when the
    # command cannot start.
    def self.spawn(command : String, args : Enumerable(String) = [] of String, *,
                   root_path : String, env : Process::Env = nil,
                   initialization_options : JSON::Any? = nil,
                   timeout : Time::Span = 30.seconds) : Client
      connection = RPC::Connection.spawn(command, args, env: env, chdir: root_path)
      new(connection, root_path: root_path, initialization_options: initialization_options, timeout: timeout)
    end

    # Connects over an existing *connection* (an in-process peer in specs)
    # and sends `initialize` immediately.
    def initialize(connection : RPC::Connection, *, root_path : String,
                   initialization_options : JSON::Any? = nil,
                   capabilities : JSON::Any = Client.default_capabilities,
                   @timeout : Time::Span = 30.seconds)
      @rpc = RPC::Endpoint.new(connection)
      @root_uri = LSP.uri_for(root_path)
      register_handlers
      send_initialize(root_path, capabilities, initialization_options)
    end

    # The capabilities this client advertises: full document sync with save
    # notifications, diagnostics, hover, definition and plain completion.
    def self.default_capabilities : JSON::Any
      JSON.parse(<<-JSON)
        {
          "general": {"positionEncodings": ["utf-8", "utf-16"]},
          "workspace": {"configuration": true, "workspaceFolders": true},
          "window": {"workDoneProgress": true},
          "textDocument": {
            "synchronization": {"dynamicRegistration": false, "didSave": true, "willSave": false},
            "publishDiagnostics": {"relatedInformation": false, "versionSupport": true},
            "hover": {"dynamicRegistration": false, "contentFormat": ["plaintext", "markdown"]},
            "definition": {"dynamicRegistration": false, "linkSupport": true},
            "completion": {
              "dynamicRegistration": false,
              "completionItem": {"snippetSupport": false, "documentationFormat": ["plaintext"]}
            }
          }
        }
        JSON
    end

    # Whether the server answered `initialize` and has not gone away.
    def ready? : Bool
      @state.ready?
    end

    # Whether the server is gone.
    def exited? : Bool
      @state.exited?
    end

    # Handles everything the server sent since the last call. Call once per
    # frame.
    def poll : Nil
      @rpc.poll.each { |note| handle_notification(note) }
      return if @state.exited? || @rpc.alive?
      @failure ||= @rpc.connection.error || "Language server exited" unless @state.shutting_down?
      @state = State::Exited
    end

    # Diagnostics last published for *uri*.
    def diagnostics(uri : String) : Array(Diagnostic)
      @diagnostics[uri]? || [] of Diagnostic
    end

    # Every URI with published diagnostics.
    def diagnostic_uris : Array(String)
      @diagnostics.keys
    end

    # The version last sent for an open document, or `nil` when closed.
    def version(uri : String) : Int32?
      @versions[uri]?
    end

    # Whether *uri* has been opened and not closed.
    def open?(uri : String) : Bool
      @versions.has_key?(uri)
    end

    # Opens a document with its full *text*.
    def did_open(uri : String, language_id : String, text : String) : Nil
      @versions[uri] = 1
      when_ready do
        @document_ends[uri] = end_position(text) if incremental_sync?
        @rpc.notify("textDocument/didOpen", {textDocument: {uri: uri, languageId: language_id, version: 1, text: text}})
      end
    end

    # An incremental server needs an explicit range even for whole-buffer
    # replacement. Use the *previous* revision's end in the negotiated units.
    def did_change(uri : String, text : String) : Nil
      version = (@versions[uri]? || 0) + 1
      @versions[uri] = version
      when_ready do
        document = {uri: uri, version: version}
        if finish = @document_ends[uri]?
          range = {start: Position.new(0, 0), end: finish}
          @document_ends[uri] = end_position(text)
          @rpc.notify("textDocument/didChange", {textDocument: document, contentChanges: [{range: range, text: text}]})
        else
          @rpc.notify("textDocument/didChange", {textDocument: document, contentChanges: [{text: text}]})
        end
      end
    end

    private def incremental_sync?
      sync = RPC.get(@server_capabilities, "textDocumentSync")
      (sync.try(&.as_i?) || sync.try(&.as_h?).try(&.["change"]?).try(&.as_i?)) == 2
    end

    private def end_position(text)
      line = text.rpartition('\n')[2]
      column = @position_encoding.utf8? ? line.bytesize : Positions.utf16_length(line)
      Position.new(text.count('\n'), column)
    end

    # Notifies that *uri* was saved, including *text* when the server asked
    # for it.
    def did_save(uri : String, text : String? = nil) : Nil
      if text && save_includes_text?
        send_notification("textDocument/didSave", {textDocument: {uri: uri}, text: text})
      else
        send_notification("textDocument/didSave", {textDocument: {uri: uri}})
      end
    end

    # Closes a document.
    def did_close(uri : String) : Nil
      @versions.delete(uri)
      when_ready do
        @document_ends.delete(uri)
        @rpc.notify("textDocument/didClose", {textDocument: {uri: uri}})
      end
    end

    # Requests hover information; the block receives the result, or `nil`
    # when there is none or the request failed.
    def hover(uri : String, position : Position, &block : Hover? -> Nil) : RPC::Request
      document_request("textDocument/hover", uri, position) { |req| block.call(Hover.from_json(req.result)) }
    end

    # Requests the definition locations of the symbol at *position*.
    def definition(uri : String, position : Position, &block : Array(Location) -> Nil) : RPC::Request
      document_request("textDocument/definition", uri, position) { |req| block.call(Location.list_from_json(req.result)) }
    end

    # Requests completion candidates at *position*.
    def completion(uri : String, position : Position, &block : Array(CompletionEntry) -> Nil) : RPC::Request
      document_request("textDocument/completion", uri, position) { |req| block.call(CompletionEntry.list_from_json(req.result)) }
    end

    # Sends `shutdown`, then `exit` once the server answers (or fails to),
    # and closes the connection.
    def shutdown : Nil
      return if @state.exited? || @state.shutting_down?
      unless @state.ready?
        @state = State::Exited
        @rpc.connection.close
        return
      end
      @state = State::ShuttingDown
      @rpc.request("shutdown", timeout: 5.seconds) do |_req|
        @rpc.notify("exit")
        @rpc.connection.close
      end
    end

    private def document_request(method : String, uri : String, position : Position, &block : RPC::Request -> Nil) : RPC::Request
      params = {textDocument: {uri: uri}, position: position}
      if @state.ready?
        @rpc.request(method, params, timeout: @timeout) { |req| block.call(req) }
      else
        req = RPC::Request.new(0_i64, method, nil, ->(r : RPC::Request) { block.call(r); nil })
        req.resolve(nil, RPC::ResponseError.new(RPC::ResponseError::REQUEST_FAILED, "Language server is not ready"))
        req
      end
    end

    private def send_notification(method : String, params) : Nil
      when_ready { @rpc.notify(method, params) }
    end

    private def when_ready(&send : -> Nil) : Nil
      if @state.ready?
        send.call
      elsif @state.starting?
        @queued << send
      end
    end

    private def save_includes_text? : Bool
      sync = RPC.get(@server_capabilities, "textDocumentSync")
      save = sync.try(&.as_h?).try(&.["save"]?)
      return false unless save
      save.as_h?.try(&.["includeText"]?).try(&.as_bool?) || false
    end

    private def send_initialize(root_path : String, capabilities : JSON::Any, options : JSON::Any?) : Nil
      params = {
        processId:             Process.pid,
        clientInfo:            {name: "garnet-code-editor", version: Garnet::CodeEditor::VERSION},
        rootPath:              root_path,
        rootUri:               @root_uri,
        workspaceFolders:      [{uri: @root_uri, name: File.basename(root_path)}],
        capabilities:          capabilities,
        initializationOptions: options,
      }
      @rpc.request("initialize", params, timeout: @timeout) { |req| finish_initialize(req) }
    end

    private def finish_initialize(req : RPC::Request) : Nil
      if err = req.error
        @failure = "initialize failed: #{err.message}"
        @state = State::Exited
        @rpc.connection.close
        return
      end
      result = req.result || JSON::Any.new(nil)
      @server_capabilities = RPC.get(result, "capabilities") || JSON::Any.new(nil)
      encoding = @server_capabilities.as_h?.try(&.["positionEncoding"]?).try(&.as_s?)
      @position_encoding = encoding == "utf-8" ? PositionEncoding::Utf8 : PositionEncoding::Utf16
      @state = State::Ready
      @rpc.notify("initialized", {} of String => String)
      @queued.each(&.call)
      @queued.clear
    end

    private def handle_notification(note : RPC::Notification) : Nil
      case note.method
      when "textDocument/publishDiagnostics"
        store_diagnostics(note.params)
      when "window/logMessage", "window/showMessage"
        type = RPC.get(note.params, "type").try(&.as_i?) || 4
        message = RPC.get(note.params, "message").try(&.as_s?) || ""
        @messages << LogMessage.new(type, message, note.method == "window/showMessage")
        @messages.shift if @messages.size > MESSAGE_LIMIT
      end
    end

    private def store_diagnostics(params : JSON::Any) : Nil
      uri = RPC.get(params, "uri").try(&.as_s?)
      return unless uri
      # Key file URIs the way `LSP.uri_for` spells them, so lookups match
      # however the server encodes them (`file:///c%3A/...` on Windows).
      uri = LSP.path_for(uri).try { |path| LSP.uri_for(path) } || uri
      list = RPC.get(params, "diagnostics").try(&.as_a?) || [] of JSON::Any
      @diagnostics[uri] = list.compact_map { |item| Diagnostic.from_json(item) }
      @diagnostics_revision += 1
    end

    private def register_handlers : Nil
      @rpc.handle("workspace/configuration") do |params|
        items = RPC.get(params, "items").try(&.as_a?) || [] of JSON::Any
        JSON::Any.new(items.map do |item|
          section = RPC.get(item, "section").try(&.as_s?)
          (section && @configuration[section]?) || JSON::Any.new(nil)
        end)
      end
      null = ->(_params : JSON::Any) { JSON::Any.new(nil) }
      {"client/registerCapability", "client/unregisterCapability",
       "window/workDoneProgress/create", "window/showMessageRequest"}.each do |method|
        @rpc.handle(method, &null)
      end
      @rpc.handle("workspace/workspaceFolders") do |_params|
        JSON::Any.new([JSON::Any.new({"uri" => JSON::Any.new(@root_uri), "name" => JSON::Any.new(File.basename(LSP.path_for(@root_uri) || "root"))})])
      end
      @rpc.handle("workspace/applyEdit") do |_params|
        JSON::Any.new({"applied" => JSON::Any.new(false), "failureReason" => JSON::Any.new("Edits from the server are not supported")})
      end
    end
  end
end
