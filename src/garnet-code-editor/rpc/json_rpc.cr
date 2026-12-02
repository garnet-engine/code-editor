require "json"

module Garnet::CodeEditor::RPC
  # The `error` member of a failed JSON-RPC response.
  record ResponseError, code : Int64, message : String, data : JSON::Any? = nil do
    # JSON-RPC's reserved code for a method the peer does not implement.
    METHOD_NOT_FOUND = -32601_i64
    # Code used locally when a request cannot complete (peer gone, timeout).
    REQUEST_FAILED = -32803_i64
    # Code used locally when a request times out.
    TIMED_OUT = -32800_i64
  end

  # A notification received from the peer.
  record Notification, method : String, params : JSON::Any

  # An outstanding request. Poll `#done?` (pull-based) or pass a block to
  # `Endpoint#request`, which runs during `Endpoint#poll` once the response
  # arrives, the request times out, or the peer dies.
  class Request
    getter id : Int64
    getter method : String
    getter result : JSON::Any? = nil
    getter error : ResponseError? = nil
    getter? done = false
    getter deadline : Time::Instant?

    def initialize(@id : Int64, @method : String, @deadline : Time::Instant?, @callback : Proc(Request, Nil)?)
    end

    # Whether the request finished with a result rather than an error.
    def success? : Bool
      @done && @error.nil?
    end

    # Completes the request and runs its callback; later calls are ignored.
    # Endpoints call this when a response arrives; owners call it to fail a
    # request that could not be sent.
    def resolve(result : JSON::Any?, error : ResponseError?) : Nil
      return if @done
      @done = true
      @result = result
      @error = error
      @callback.try &.call(self)
    end
  end

  # A JSON-RPC 2.0 endpoint over a `Connection`: numbered requests with
  # pending futures, notifications both ways, and handlers that answer the
  # peer's requests.
  #
  # Nothing happens in the background beyond moving bytes: responses,
  # notifications and the peer's requests are all handled inside `#poll`,
  # which the owner calls once per frame on its own fiber.
  #
  # ```
  # rpc = RPC::Endpoint.new(RPC::Connection.spawn("crystalline"))
  # rpc.request("initialize", {processId: nil, rootUri: nil, capabilities: {} of String => String}) do |req|
  #   puts req.result
  # end
  # loop { rpc.poll.each { |note| puts note.method } }
  # ```
  class Endpoint
    getter connection : Connection
    getter pending = {} of Int64 => Request
    @next_id = 0_i64
    @handlers = {} of String => Proc(JSON::Any, JSON::Any)

    def initialize(@connection : Connection)
    end

    # Sends request *method* with *params* (anything with `#to_json`, or
    # `nil` to omit them). A request with *timeout* fails with
    # `ResponseError::TIMED_OUT` once that long has passed.
    def request(method : String, params = nil, *, timeout : Time::Span? = nil) : Request
      start_request(method, params, timeout, nil)
    end

    # Like `#request`, also running *callback* from `#poll` when the request
    # completes in any way.
    def request(method : String, params = nil, *, timeout : Time::Span? = nil, &callback : Request -> Nil) : Request
      start_request(method, params, timeout, callback)
    end

    # Sends notification *method*. Returns `false` when the peer is gone.
    def notify(method : String, params = nil) : Bool
      @connection.send(JSON.build do |json|
        json.object do
          json.field "jsonrpc", "2.0"
          json.field "method", method
          json.field("params") { params.to_json(json) } unless params.nil?
        end
      end)
    end

    # Answers the peer's requests for *method* with the block's result. The
    # block may raise to send an error response. Unhandled methods get
    # `METHOD_NOT_FOUND`.
    def handle(method : String, &block : JSON::Any -> JSON::Any) : Nil
      @handlers[method] = block
    end

    # Whether the underlying connection can still carry messages.
    def alive? : Bool
      @connection.alive?
    end

    # Processes everything received since the last call: resolves pending
    # requests (running their callbacks), answers the peer's requests, fails
    # timed-out requests, and fails every pending request once the peer is
    # gone. Returns the notifications received, in order.
    def poll : Array(Notification)
      Fiber.yield
      # Sample liveness first: everything the peer sent before it went away
      # is already queued, so it is handled before pending requests fail.
      gone = !@connection.alive?
      notifications = [] of Notification
      @connection.drain.each { |message| dispatch(message, notifications) }
      expire_requests
      fail_all_pending if gone
      notifications
    end

    private def start_request(method : String, params, timeout : Time::Span?, callback : Proc(Request, Nil)?) : Request
      @next_id += 1
      id = @next_id
      request = Request.new(id, method, timeout.try { |span| Time.instant + span }, callback)
      body = JSON.build do |json|
        json.object do
          json.field "jsonrpc", "2.0"
          json.field "id", id
          json.field "method", method
          json.field("params") { params.to_json(json) } unless params.nil?
        end
      end
      if @connection.send(body)
        @pending[id] = request
      else
        request.resolve(nil, ResponseError.new(ResponseError::REQUEST_FAILED, "#{@connection.name} is not running"))
      end
      request
    end

    private def dispatch(message : JSON::Any, notifications : Array(Notification)) : Nil
      hash = message.as_h?
      return unless hash
      method = hash["method"]?.try(&.as_s?)
      id = hash["id"]?
      if method && id && !id.raw.nil?
        answer(id, method, hash["params"]? || JSON::Any.new(nil))
      elsif method
        notifications << Notification.new(method, hash["params"]? || JSON::Any.new(nil))
      elsif id
        resolve_response(id, hash)
      end
    end

    private def resolve_response(id : JSON::Any, hash : Hash(String, JSON::Any)) : Nil
      key = id.as_i64? || id.as_s?.try(&.to_i64?)
      return unless key
      request = @pending.delete(key)
      return unless request
      if err = hash["error"]?
        request.resolve(nil, parse_error(err))
      else
        request.resolve(hash["result"]? || JSON::Any.new(nil), nil)
      end
    end

    private def parse_error(err : JSON::Any) : ResponseError
      code = RPC.get(err, "code").try(&.as_i64?) || ResponseError::REQUEST_FAILED
      message = RPC.get(err, "message").try(&.as_s?) || "Unknown error"
      ResponseError.new(code, message, RPC.get(err, "data"))
    end

    private def answer(id : JSON::Any, method : String, params : JSON::Any) : Nil
      handler = @handlers[method]?
      body = JSON.build do |json|
        json.object do
          json.field "jsonrpc", "2.0"
          json.field "id", id
          if handler
            begin
              result = handler.call(params)
              json.field "result", result
            rescue ex
              write_error(json, -32603_i64, ex.message || ex.class.name)
            end
          else
            write_error(json, ResponseError::METHOD_NOT_FOUND, "Method not found: #{method}")
          end
        end
      end
      @connection.send(body)
    end

    private def write_error(json : JSON::Builder, code : Int64, message : String) : Nil
      json.field "error" do
        json.object do
          json.field "code", code
          json.field "message", message
        end
      end
    end

    private def expire_requests : Nil
      return if @pending.empty?
      now = Time.instant
      expired = @pending.values.select { |req| req.deadline.try { |limit| now >= limit } }
      expired.each do |req|
        @pending.delete(req.id)
        req.resolve(nil, ResponseError.new(ResponseError::TIMED_OUT, "#{req.method} timed out"))
      end
    end

    private def fail_all_pending : Nil
      return if @pending.empty?
      reason = @connection.error || "#{@connection.name} exited"
      requests = @pending.values
      @pending.clear
      requests.each { |req| req.resolve(nil, ResponseError.new(ResponseError::REQUEST_FAILED, reason)) }
    end
  end
end
