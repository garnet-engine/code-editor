require "json"
require "../../src/garnet-code-editor"

# In-process protocol peers for specs: each runs on a fiber, talking framed
# JSON over a pair of pipes, so no language server or debug adapter needs
# to be installed.
module FakePeers
  alias RPC = Garnet::CodeEditor::RPC

  # Connects a client-side `RPC::Connection` to a peer whose handler
  # receives each decoded message and a writer for replies.
  def self.connect(name : String, &handler : JSON::Any, Proc(String, Nil) -> Nil) : RPC::Connection
    client_in, server_out = IO.pipe
    server_in, client_out = IO.pipe
    write = ->(body : String) do
      RPC::Framing.write(server_out, body)
  rescue IO::Error
    end
    spawn(name: "#{name}.peer") do
      while body = RPC::Framing.read(server_in)
        handler.call(JSON.parse(body), write)
      end
    rescue IO::Error
    ensure
      server_out.close rescue nil
    end
    RPC::Connection.new(client_in, client_out, name: name)
  end

  # Spins *timeout* until the block is truthy, running *pump* (usually a
  # `poll`) each turn. Raises when the condition never holds.
  def self.wait_until(timeout : Time::Span = 5.seconds, pump : Proc(Nil)? = nil, &condition : -> Bool) : Nil
    deadline = Time.instant + timeout
    until condition.call
      pump.try &.call
      raise "Timed out waiting for condition" if Time.instant > deadline
      sleep 1.millisecond
    end
  end

  # A minimal language server: diagnostics for every line containing
  # `oops`, hover, definition and completion answers, and a
  # `workspace/configuration` request sent to the client after
  # `initialized`.
  class LanguageServer
    getter received = [] of String
    getter documents = {} of String => String
    getter config_reply : JSON::Any? = nil
    getter initialize_params : JSON::Any? = nil
    property sync_kind = 1
    getter changes = [] of JSON::Any
    property definition_uri : String = "file:///tmp/definition.cr"
    property position_encoding : String? = nil
    getter connection : RPC::Connection

    def initialize
      @connection = FakePeers.connect("fake-lsp") { |msg, write| handle(msg, write) }
    end

    private def handle(msg : JSON::Any, write : Proc(String, Nil)) : Nil
      method = msg["method"]?.try(&.as_s)
      id = msg["id"]?
      if method.nil?
        # A response to our own request.
        @config_reply = msg["result"]?
        return
      end
      @received << method
      params = msg["params"]? || JSON::Any.new(nil)
      result = respond(method, params, write)
      write.call({jsonrpc: "2.0", id: id, result: result}.to_json) if id
    end

    private def respond(method : String, params : JSON::Any, write : Proc(String, Nil)) : JSON::Any?
      case method
      when "initialize"
        @initialize_params = params
        caps = JSON.parse(<<-JSON).as_h
          {
            "textDocumentSync": {"openClose": true, "change": #{@sync_kind}, "save": {"includeText": true}},
            "hoverProvider": true,
            "definitionProvider": true,
            "completionProvider": {"triggerCharacters": ["."]}
          }
          JSON
        @position_encoding.try { |encoding| caps["positionEncoding"] = JSON::Any.new(encoding) }
        JSON::Any.new({"capabilities" => JSON::Any.new(caps)})
      when "initialized"
        write.call({jsonrpc: "2.0", id: 900, method: "workspace/configuration",
                    params: {items: [{section: "crystalline"}, {section: "other"}]}}.to_json)
        nil
      when "textDocument/didOpen"
        doc = params["textDocument"]
        update(doc["uri"].as_s, doc["text"].as_s, write)
        nil
      when "textDocument/didChange"
        @changes << params["contentChanges"][0]
        update(params["textDocument"]["uri"].as_s, params["contentChanges"][0]["text"].as_s, write)
        nil
      when "textDocument/didSave"
        uri = params["textDocument"]["uri"].as_s
        params["text"]?.try { |text| update(uri, text.as_s, write) }
        nil
      when "textDocument/didClose"
        @documents.delete(params["textDocument"]["uri"].as_s)
        nil
      when "textDocument/hover"
        line = params["position"]["line"].as_i
        JSON.parse({contents: {kind: "markdown", value: "```crystal\ndef hover_line_#{line}\n```"}}.to_json)
      when "textDocument/definition"
        JSON.parse([{uri: @definition_uri, range: {start: {line: 1, character: 2}, end: {line: 1, character: 5}}}].to_json)
      when "textDocument/completion"
        JSON.parse({isIncomplete: false, items: [
          {label: "remote_method", kind: 2, detail: "Hero#remote_method"},
          {label: "remote_field", kind: 5},
        ]}.to_json)
      when "shutdown"
        nil
      when "exit"
        @connection.close
        nil
      end
    end

    private def update(uri : String, text : String, write : Proc(String, Nil)) : Nil
      @documents[uri] = text
      diagnostics = [] of JSON::Any
      text.lines.each_with_index do |line, row|
        next unless col = line.index("oops")
        diagnostics << JSON.parse({
          range: {start: {line: row, character: col}, end: {line: row, character: col + 4}},
          severity: 1, source: "fake", message: "undefined method 'oops'",
        }.to_json)
      end
      write.call({jsonrpc: "2.0", method: "textDocument/publishDiagnostics",
                  params: {uri: uri, diagnostics: diagnostics}}.to_json)
    end
  end

  # A minimal debug adapter that follows lldb-dap's handshake: `initialized`
  # after attach, the attach response after `configurationDone`, then a
  # breakpoint stop when any breakpoint was set.
  class DebugAdapter
    getter commands = [] of String
    getter breakpoint_lines = {} of String => Array(Int32)
    getter attach_args : JSON::Any? = nil
    getter source_path : String
    getter connection : RPC::Connection
    @seq = 0
    @attach_seq : Int64? = nil
    @step_line = 10

    def initialize(@source_path : String)
      @connection = FakePeers.connect("fake-dap") { |msg, write| handle(msg, write) }
    end

    private def handle(msg : JSON::Any, write : Proc(String, Nil)) : Nil
      return unless msg["type"]?.try(&.as_s) == "request"
      command = msg["command"].as_s
      @commands << command
      seq = msg["seq"].as_i64
      args = msg["arguments"]? || JSON::Any.new(nil)
      case command
      when "initialize"
        respond(write, seq, command, {supportsConfigurationDoneRequest: true})
      when "attach", "launch"
        @attach_args = args
        @attach_seq = seq
        event(write, "initialized", nil)
      when "setBreakpoints"
        path = args["source"]["path"].as_s
        lines = args["breakpoints"].as_a.map(&.["line"].as_i)
        @breakpoint_lines[path] = lines
        respond(write, seq, command, {breakpoints: lines.map { |line| {verified: true, line: line} }})
      when "configurationDone"
        respond(write, seq, command, nil)
        @attach_seq.try { |attach| respond(write, attach, "attach", nil) }
        event(write, "output", {category: "console", output: "attached\n"})
        unless @breakpoint_lines.values.flatten.empty?
          @step_line = @breakpoint_lines.values.flatten.first
          event(write, "stopped", {reason: "breakpoint", threadId: 1, allThreadsStopped: true})
        end
      else
        respond_execution(write, seq, command, args)
      end
    end

    private def respond_execution(write : Proc(String, Nil), seq : Int64, command : String, args : JSON::Any) : Nil
      case command
      when "threads"
        respond(write, seq, command, {threads: [{id: 1, name: "main"}]})
      when "stackTrace"
        respond(write, seq, command, {stackFrames: [
          {id: 100, name: "Game#update", line: @step_line, column: 1, source: {path: @source_path}},
          {id: 101, name: "main", line: 3, column: 1, source: {path: @source_path}},
        ], totalFrames: 2})
      when "scopes"
        respond(write, seq, command, {scopes: [
          {name: "Locals", variablesReference: 1000 + args["frameId"].as_i, expensive: false},
          {name: "Registers", variablesReference: 2000, expensive: true},
        ]})
      when "variables"
        respond(write, seq, command, {variables: variables(args["variablesReference"].as_i)})
      when "continue"
        respond(write, seq, command, {allThreadsContinued: true})
        event(write, "continued", {threadId: 1})
      when "next", "stepIn", "stepOut"
        respond(write, seq, command, nil)
        @step_line += 1
        event(write, "stopped", {reason: "step", threadId: 1})
      when "pause"
        respond(write, seq, command, nil)
        event(write, "stopped", {reason: "pause", threadId: 1})
      when "disconnect"
        respond(write, seq, command, nil)
        @connection.close
      else
        respond(write, seq, command, nil, success: false)
      end
    end

    private def variables(reference : Int32)
      case reference
      when 1100 then [{name: "hero", value: "Hero", type: "Hero", variablesReference: 5000},
                      {name: "dt", value: "0.016", type: "Float32", variablesReference: 0}]
      when 1101 then [{name: "argc", value: "1", type: "Int32", variablesReference: 0}]
      when 5000 then [{name: "hp", value: "42", type: "Int32", variablesReference: 0}]
      else           [] of NamedTuple(name: String, value: String, type: String, variablesReference: Int32)
      end
    end

    private def respond(write : Proc(String, Nil), request_seq : Int64, command : String, body, *, success : Bool = true) : Nil
      @seq += 1
      write.call({seq: @seq, type: "response", request_seq: request_seq, command: command,
                  success: success, body: body}.to_json)
    end

    private def event(write : Proc(String, Nil), name : String, body) : Nil
      @seq += 1
      write.call({seq: @seq, type: "event", event: name, body: body}.to_json)
    end
  end
end
