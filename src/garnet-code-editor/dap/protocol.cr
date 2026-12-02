require "json"

module Garnet::CodeEditor::DAP
  # A stack frame of the stopped thread.
  record StackFrame, id : Int64, name : String, path : String?, line : Int32, column : Int32 do
    def self.from_json(any : JSON::Any) : StackFrame?
      id = RPC.get(any, "id").try(&.as_i64?)
      return unless id
      source = RPC.get(any, "source")
      path = source.try { |src| RPC.get(src, "path").try(&.as_s?) }
      new(id, RPC.get(any, "name").try(&.as_s?) || "??", path,
        RPC.get(any, "line").try(&.as_i?) || 0, RPC.get(any, "column").try(&.as_i?) || 0)
    end
  end

  # A variable scope (locals, globals, registers) of a frame.
  record Scope, name : String, variables_reference : Int64, expensive : Bool do
    def self.from_json(any : JSON::Any) : Scope?
      ref = RPC.get(any, "variablesReference").try(&.as_i64?)
      return unless ref
      new(RPC.get(any, "name").try(&.as_s?) || "Scope", ref, RPC.get(any, "expensive").try(&.as_bool?) || false)
    end
  end

  # A variable; `#variables_reference` is non-zero when it has children.
  record Variable, name : String, value : String, type : String?, variables_reference : Int64 do
    def self.from_json(any : JSON::Any) : Variable?
      name = RPC.get(any, "name").try(&.as_s?)
      return unless name
      new(name, RPC.get(any, "value").try(&.as_s?) || "", RPC.get(any, "type").try(&.as_s?),
        RPC.get(any, "variablesReference").try(&.as_i64?) || 0_i64)
    end

    # Whether the variable can be expanded.
    def expandable? : Bool
      @variables_reference > 0
    end
  end

  # A breakpoint as the adapter resolved it.
  record Breakpoint, line : Int32, verified : Bool, message : String? = nil do
    def self.from_json(any : JSON::Any, requested : Int32) : Breakpoint
      new(RPC.get(any, "line").try(&.as_i?) || requested, RPC.get(any, "verified").try(&.as_bool?) || false,
        RPC.get(any, "message").try(&.as_s?))
    end
  end

  # A debuggee thread.
  record ThreadInfo, id : Int64, name : String

  # An event received from the adapter.
  record Event, event : String, body : JSON::Any

  # One `output` event's text and category (`console`, `stdout`, `stderr`).
  record OutputLine, category : String, text : String

  # An outstanding request to the adapter. Poll `#done?` or pass a block to
  # `Endpoint#request`.
  class Response
    getter seq : Int64
    getter command : String
    getter? done = false
    getter? success = false
    getter message : String? = nil
    getter body : JSON::Any = JSON::Any.new(nil)
    getter deadline : Time::Instant?

    def initialize(@seq : Int64, @command : String, @deadline : Time::Instant?, @callback : Proc(Response, Nil)?)
    end

    # Completes the response and runs its callback; later calls are ignored.
    def resolve(success : Bool, message : String?, body : JSON::Any) : Nil
      return if @done
      @done = true
      @success = success
      @message = message
      @body = body
      @callback.try &.call(self)
    end
  end

  # The Debug Adapter Protocol message layer: `seq`-numbered requests,
  # `request_seq` responses, events, and the adapter's reverse requests,
  # over the same `Content-Length` framing as LSP (`RPC::Connection`).
  # Everything is handled inside `#poll`.
  class Endpoint
    getter connection : RPC::Connection
    getter pending = {} of Int64 => Response
    @seq = 0_i64
    @handlers = {} of String => Proc(JSON::Any, JSON::Any?)

    def initialize(@connection : RPC::Connection)
    end

    # Sends *command* with *arguments* (anything with `#to_json`).
    def request(command : String, arguments = nil, *, timeout : Time::Span? = nil) : Response
      start(command, arguments, timeout, nil)
    end

    # Like `#request`, running *callback* from `#poll` on completion.
    def request(command : String, arguments = nil, *, timeout : Time::Span? = nil, &callback : Response -> Nil) : Response
      start(command, arguments, timeout, callback)
    end

    # Answers the adapter's reverse requests for *command* (such as
    # `runInTerminal`): the block returns the response body, or `nil` to
    # refuse. Unhandled commands are refused.
    def handle(command : String, &block : JSON::Any -> JSON::Any?) : Nil
      @handlers[command] = block
    end

    # Whether the adapter connection can still carry messages.
    def alive? : Bool
      @connection.alive?
    end

    # Handles everything received since the last call and returns the
    # events, in order.
    def poll : Array(Event)
      Fiber.yield
      gone = !@connection.alive?
      events = [] of Event
      @connection.drain.each { |message| dispatch(message, events) }
      expire
      fail_all if gone
      events
    end

    private def start(command : String, arguments, timeout : Time::Span?, callback : Proc(Response, Nil)?) : Response
      @seq += 1
      response = Response.new(@seq, command, timeout.try { |span| Time.instant + span }, callback)
      body = JSON.build do |json|
        json.object do
          json.field "seq", @seq
          json.field "type", "request"
          json.field "command", command
          json.field("arguments") { arguments.to_json(json) } unless arguments.nil?
        end
      end
      if @connection.send(body)
        @pending[@seq] = response
      else
        response.resolve(false, "#{@connection.name} is not running", JSON::Any.new(nil))
      end
      response
    end

    private def dispatch(message : JSON::Any, events : Array(Event)) : Nil
      case RPC.get(message, "type").try(&.as_s?)
      when "response"
        seq = RPC.get(message, "request_seq").try(&.as_i64?)
        if seq && (response = @pending.delete(seq))
          response.resolve(RPC.get(message, "success").try(&.as_bool?) || false,
            RPC.get(message, "message").try(&.as_s?), RPC.get(message, "body") || JSON::Any.new(nil))
        end
      when "event"
        events << Event.new(RPC.get(message, "event").try(&.as_s?) || "", RPC.get(message, "body") || JSON::Any.new(nil))
      when "request"
        answer(message)
      end
    end

    private def answer(message : JSON::Any) : Nil
      command = RPC.get(message, "command").try(&.as_s?) || ""
      body = @handlers[command]?.try &.call(RPC.get(message, "arguments") || JSON::Any.new(nil))
      @seq += 1
      @connection.send(JSON.build do |json|
        json.object do
          json.field "seq", @seq
          json.field "type", "response"
          json.field "request_seq", RPC.get(message, "seq").try(&.as_i64?) || 0
          json.field "command", command
          json.field "success", !body.nil?
          if body
            json.field "body", body
          else
            json.field "message", "#{command} is not supported"
          end
        end
      end)
    end

    private def expire : Nil
      return if @pending.empty?
      now = Time.instant
      @pending.values.select { |res| res.deadline.try { |limit| now >= limit } }.each do |res|
        @pending.delete(res.seq)
        res.resolve(false, "#{res.command} timed out", JSON::Any.new(nil))
      end
    end

    private def fail_all : Nil
      return if @pending.empty?
      reason = @connection.error || "#{@connection.name} exited"
      responses = @pending.values
      @pending.clear
      responses.each(&.resolve(false, reason, JSON::Any.new(nil)))
    end
  end
end
