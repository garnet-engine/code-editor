require "spec"
require "file_utils"
require "garnet-ui/testing"
require "./support/fonts"
require "./support/fake_peers"

private alias CE = Garnet::CodeEditor

describe "Slang source tools" do
  it "recognizes shader files and snippets, with Slang types, functions and comments" do
    buffer = CE::CodeBuffer.new("import garnet.lighting;\nfloat4 surface(float3 normal) { return float4(normal, 1); }\nfl", path: "water.slang")
    buffer.language.try(&.id).should eq("slang")
    CE::CodeBuffer.new("float4", language_id: "slang").language.try(&.display_name).should eq("Slang")
    spans = buffer.highlights_for_lines(0, 1)
    spans.find!(&.start_byte.==(0)).capture.should eq("keyword")
    spans.find!(&.start_byte.==(buffer.line_start(1))).capture.should eq("type")
    buffer.set_cursor(buffer.text.bytesize)
    engine = CE::AutocompleteEngine.new
    labels = engine.complete(buffer)[1].map(&.label)
    labels.should contain("float4")
    labels.should_not contain("Float64")
    buffer.replace_contents("float4 surface(float3 n) { return float4(n,1); }\nsur")
    buffer.set_cursor(buffer.text.bytesize)
    engine.complete(buffer)[1].find!(&.label.==("surface")).kind.should eq("fn")
    buffer.replace_contents("float3 sun;\n// sat")
    buffer.set_cursor(buffer.text.bytesize)
    engine.complete(buffer)[1].should be_empty
    buffer.set_cursor(0)
    buffer.toggle_comment
    buffer.text.should start_with("// ")
    CE::CodeBuffer.new("float a;", path: "a.frag").language.try(&.id).should eq("glsl")
  end
end

describe "Embedded shader pane" do
  it "keeps compiler diagnostics, sends the latest edits before F12 and delegates external jumps" do
    server = FakePeers::LanguageServer.new
    root = Dir.tempdir
    client = CE::LSP::Client.new(server.connection, root_path: root)
    client.configuration["other"] = JSON.parse(%(["shared"]))
    pane = CE::CodePane.new(SpecFonts.family, workspace_root: root)
    pane.attach_language_client(client, [".slang"], "slang")
    path = File.join(root, "water.slang")
    buf = pane.open_buffer(CE::CodeBuffer.new("oops", path: path))
    pane.build_diagnostics = [CE::EditorDiagnostic.new(0, 3, 0, CE::LSP::Severity::Warning, "Compiler warning")]
    time = Time.instant
    poll = -> { pane.poll_language_tools(time) }
    FakePeers.wait_until(pump: poll) { pane.editor.diagnostics.size == 2 }
    server.config_reply.should eq(JSON.parse(%([null, ["shared"]])))
    pane.editor.diagnostics.any?(&.message.==("Compiler warning")).should be_true
    buf.replace_contents("float4 changed;")
    target = nil.as(String?)
    pane.on_definition = ->(loc : CE::LSP::Location, _encoding : CE::LSP::PositionEncoding) { target = loc.uri; nil }
    pane.editor.go_to_definition
    FakePeers.wait_until(pump: poll) { !target.nil? }
    target.should eq(server.definition_uri)
    server.documents[CE::LSP.uri_for(path)].should eq(buf.text)
    pane.active_buffer.should be(buf)
    pane.editor.diagnostics.should be_empty
  ensure
    client.try(&.rpc.connection.close)
  end
end
