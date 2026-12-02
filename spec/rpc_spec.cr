require "spec"
require "./support/fake_peers"

private alias RPC = Garnet::CodeEditor::RPC

describe Garnet::CodeEditor::RPC do
  it "frames and reads Content-Length messages, tolerating extra headers" do
    io = IO::Memory.new
    RPC::Framing.write(io, %({"a":"é"}))
    io << "Content-Type: application/vscode-jsonrpc; charset=utf-8\r\ncontent-length: 2\r\n\r\n{}"
    io.rewind
    RPC::Framing.read(io).should eq(%({"a":"é"}))
    RPC::Framing.read(io).should eq("{}")
    RPC::Framing.read(io).should be_nil
    RPC::Framing.encode("{}").should eq("Content-Length: 2\r\n\r\n{}")
  end

  it "rejects frames without a valid Content-Length and truncated bodies" do
    expect_raises(RPC::ProtocolError) { RPC::Framing.read(IO::Memory.new("X-Other: 1\r\n\r\n{}")) }
    expect_raises(RPC::ProtocolError) { RPC::Framing.read(IO::Memory.new("Content-Length: nope\r\n\r\n")) }
    expect_raises(IO::EOFError) { RPC::Framing.read(IO::Memory.new("Content-Length: 10\r\n\r\n{}")) }
  end

  it "exchanges requests, notifications and server requests with an in-process peer" do
    conn = FakePeers.connect("echo") do |msg, write|
      if msg["method"]?.try(&.as_s) == "sum"
        total = msg["params"].as_a.sum(&.as_i)
        write.call({jsonrpc: "2.0", id: msg["id"], result: total}.to_json)
        write.call({jsonrpc: "2.0", method: "progress", params: {done: true}}.to_json)
        write.call({jsonrpc: "2.0", id: "srv-1", method: "client/ask", params: {q: 1}}.to_json)
        write.call({jsonrpc: "2.0", id: "srv-2", method: "client/unknown"}.to_json)
      elsif msg["method"]?.try(&.as_s) == "fail"
        write.call({jsonrpc: "2.0", id: msg["id"], error: {code: -32602, message: "bad params"}}.to_json)
      elsif msg["id"]? && msg["method"]?.nil?
        write.call({jsonrpc: "2.0", method: "answer", params: msg}.to_json)
      end
    end
    rpc = RPC::Endpoint.new(conn)
    rpc.handle("client/ask") { |params| JSON::Any.new(params["q"].as_i64 + 1) }

    callback_result = nil
    sum = rpc.request("sum", [1, 2, 3]) { |req| callback_result = req.result }
    failed = rpc.request("fail", {x: 1})
    notes = [] of RPC::Notification
    FakePeers.wait_until(pump: -> { notes.concat(rpc.poll); nil }) { notes.count(&.method.==("answer")) >= 2 }

    sum.success?.should be_true
    sum.result.should eq(JSON::Any.new(6_i64))
    callback_result.should eq(JSON::Any.new(6_i64))
    failed.done?.should be_true
    failed.error.try(&.message).should eq("bad params")
    failed.error.try(&.code).should eq(-32602)
    notes.first.method.should eq("progress")
    answers = notes.select(&.method.==("answer")).map(&.params)
    answers.find(&.["id"].==("srv-1")).try(&.["result"]).should eq(JSON::Any.new(2_i64))
    answers.find(&.["id"].==("srv-2")).try(&.["error"]["code"]).should eq(JSON::Any.new(RPC::ResponseError::METHOD_NOT_FOUND))
    rpc.pending.should be_empty
    conn.close
  end

  it "times out requests that get no answer" do
    conn = FakePeers.connect("silent") { |_msg, _write| }
    rpc = RPC::Endpoint.new(conn)
    req = rpc.request("never", timeout: 20.milliseconds)
    FakePeers.wait_until(pump: -> { rpc.poll; nil }) { req.done? }
    req.error.try(&.code).should eq(RPC::ResponseError::TIMED_OUT)
    conn.close
  end

  it "talks to a child process over stdio and notices when it exits" do
    # `cat` echoes every frame back, then exits when its stdin closes.
    conn = RPC::Connection.spawn("cat")
    conn.send(%({"jsonrpc":"2.0","method":"ping","params":[1]})).should be_true
    messages = [] of JSON::Any
    FakePeers.wait_until { messages.concat(conn.drain); !messages.empty? }
    messages.first["method"].should eq("ping")
    conn.alive?.should be_true
    conn.close
    FakePeers.wait_until { conn.exited? }
    conn.exit_code.should eq(0)
    conn.send("{}").should be_false
  end

  it "fails pending requests when the server dies" do
    conn = RPC::Connection.spawn("sh", ["-c", "read line; echo boom >&2; exit 3"])
    rpc = RPC::Endpoint.new(conn)
    req = rpc.request("initialize", {processId: nil})
    FakePeers.wait_until(pump: -> { rpc.poll; nil }) { req.done? && conn.exited? }
    req.success?.should be_false
    req.error.try(&.code).should eq(RPC::ResponseError::REQUEST_FAILED)
    conn.exit_code.should eq(3)
    FakePeers.wait_until { conn.stderr_lines.includes?("boom") }
    rpc.request("later").error.should_not be_nil
  end

  it "raises when the server command does not exist" do
    expect_raises(File::NotFoundError) do
      RPC::Connection.spawn("/nonexistent/garnet-language-server")
    end
  end
end
