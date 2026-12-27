require "spec"
require "file_utils"
require "garnet-ui/testing"
require "./support/fonts"
require "./support/fake_peers"

private alias LSP = Garnet::CodeEditor::LSP

private def temp_dir(tag : String) : String
  dir = File.join(Dir.tempdir, "garnet-#{tag}-#{Random::Secure.hex(6)}")
  Dir.mkdir_p(dir)
  dir
end

private def pump(client : LSP::Client) : Proc(Nil)
  -> { client.poll; nil }
end

describe Garnet::CodeEditor::LSP do
  it "converts between byte offsets and UTF-16 or UTF-8 positions" do
    buf = Garnet::CodeEditor::CodeBuffer.new("a = 1\nx = \"😀é\" + y\n", path: "pos.cr")
    y = buf.text.byte_index("y").as(Int32)
    LSP::Positions.to_lsp(buf, y).should eq(LSP::Position.new(1, 12))
    LSP::Positions.to_lsp(buf, y, LSP::PositionEncoding::Utf8).should eq(LSP::Position.new(1, 15))
    LSP::Positions.to_byte(buf, LSP::Position.new(1, 12)).should eq(y)
    LSP::Positions.to_byte(buf, LSP::Position.new(1, 15), LSP::PositionEncoding::Utf8).should eq(y)
    LSP::Positions.to_byte(buf, LSP::Position.new(1, 999)).should eq(buf.line_end(1))
    LSP::Positions.to_byte(buf, LSP::Position.new(99, 0)).should eq(buf.text.bytesize)
    {% if flag?(:win32) %}
      uri = LSP.uri_for("C:\\tmp\\with space\\a.cr")
      uri.should eq("file:///C:/tmp/with%20space/a.cr")
      LSP.path_for(uri).should eq("C:\\tmp\\with space\\a.cr")
    {% else %}
      uri = LSP.uri_for("/tmp/with space/a.cr")
      uri.should eq("file:///tmp/with%20space/a.cr")
      LSP.path_for(uri).should eq("/tmp/with space/a.cr")
    {% end %}
    LSP.path_for("untitled:1").should be_nil
  end

  it "converts Windows drive and UNC paths to and from file URIs" do
    LSP.windows_uri_for("C:\\Users\\dev\\my game\\src\\hero.cr").should eq("file:///C:/Users/dev/my%20game/src/hero.cr")
    LSP.windows_uri_for("d:\\x.cr").should eq("file:///D:/x.cr")
    LSP.windows_uri_for("\\\\server\\share\\a b.cr").should eq("file://server/share/a%20b.cr")
    LSP.windows_path_for(URI.parse("file:///C:/Users/dev/my%20game/src/hero.cr")).should eq("C:\\Users\\dev\\my game\\src\\hero.cr")
    LSP.windows_path_for(URI.parse("file:///c%3A/x.cr")).should eq("C:\\x.cr")
    LSP.windows_path_for(URI.parse("file://server/share/a%20b.cr")).should eq("\\\\server\\share\\a b.cr")
    LSP.windows_path_for(URI.parse("file:///tmp/definition.cr")).should eq("/tmp/definition.cr")
    ["C:\\a\\b.cr", "\\\\host\\share\\c.cr"].each do |path|
      LSP.windows_path_for(URI.parse(LSP.windows_uri_for(path))).should eq(path)
    end
  end

  it "initializes, syncs documents, stores diagnostics and answers requests" do
    server = FakePeers::LanguageServer.new
    root = temp_dir("lsp-client")
    client = LSP::Client.new(server.connection, root_path: root)
    uri = LSP.uri_for(File.join(root, "hero.cr"))

    # Notifications sent before the server is ready are queued.
    client.did_open(uri, "crystal", "hero = 1\noops\n")
    client.state.should eq(LSP::Client::State::Starting)
    early = nil.as(LSP::Hover?)
    client.hover(uri, LSP::Position.new(0, 0)) { |hover| early = hover }
    early.should be_nil

    FakePeers.wait_until(pump: pump(client)) { client.diagnostics(uri).size == 1 }
    client.ready?.should be_true
    params = server.initialize_params.as(JSON::Any)
    params["rootUri"].should eq(LSP.uri_for(root))
    params["processId"].should eq(Process.pid)
    params["capabilities"]["textDocument"]["hover"]?.should_not be_nil
    server.received.first(3).should eq(["initialize", "initialized", "textDocument/didOpen"])
    FakePeers.wait_until(pump: pump(client)) { !server.config_reply.nil? }
    server.config_reply.should eq(JSON.parse("[null, null]"))

    diag = client.diagnostics(uri).first
    diag.severity.should eq(LSP::Severity::Error)
    diag.range.start.should eq(LSP::Position.new(1, 0))
    diag.message.should eq("undefined method 'oops'")
    diag.source.should eq("fake")
    revision = client.diagnostics_revision

    client.did_change(uri, "hero = 2\n")
    client.version(uri).should eq(2)
    FakePeers.wait_until(pump: pump(client)) { client.diagnostics_revision > revision }
    client.diagnostics(uri).should be_empty

    hover = nil.as(LSP::Hover?)
    locations = [] of LSP::Location
    entries = [] of LSP::CompletionEntry
    client.hover(uri, LSP::Position.new(3, 1)) { |result| hover = result }
    client.definition(uri, LSP::Position.new(0, 1)) { |result| locations = result }
    req = client.completion(uri, LSP::Position.new(0, 2)) { |result| entries = result }
    FakePeers.wait_until(pump: pump(client)) { req.done? && !hover.nil? }
    hover.try(&.text).should eq("def hover_line_3")
    locations.map(&.path).should eq(["/tmp/definition.cr"])
    locations.first.range.start.should eq(LSP::Position.new(1, 2))
    entries.map(&.label).should eq(["remote_method", "remote_field"])
    entries.first.to_item.kind.should eq("fn")
    entries.last.to_item.kind.should eq("prop")

    client.did_save(uri, "saved = oops\n")
    FakePeers.wait_until(pump: pump(client)) { client.diagnostics(uri).size == 1 }
    server.documents[uri].should eq("saved = oops\n")
    client.did_close(uri)
    client.open?(uri).should be_false

    client.shutdown
    FakePeers.wait_until(pump: pump(client)) { client.exited? }
    server.received.last(2).should eq(["shutdown", "exit"])
    client.failure.should be_nil
  ensure
    FileUtils.rm_rf(root) if root
  end

  it "uses the UTF-8 position encoding when the server picks it" do
    server = FakePeers::LanguageServer.new
    server.position_encoding = "utf-8"
    client = LSP::Client.new(server.connection, root_path: Dir.tempdir)
    FakePeers.wait_until(pump: pump(client)) { client.ready? }
    client.position_encoding.should eq(LSP::PositionEncoding::Utf8)
    client.shutdown
  end

  it "reports a server that dies" do
    conn = Garnet::CodeEditor::RPC::Connection.spawn("sh", ["-c", "read line; exit 1"])
    client = LSP::Client.new(conn, root_path: Dir.tempdir)
    FakePeers.wait_until(pump: pump(client)) { client.exited? }
    client.failure.should_not be_nil
    client.did_open("file:///x.cr", "crystal", "")
    client.poll
  end

  it "goes to the definition on a click with the command modifier" do
    root = temp_dir("lsp-click")
    hero = File.join(root, "hero.cr")
    target = File.join(root, "target.cr")
    File.write(hero, "class Hero\n  def run\n    oops\n  end\nend\n")
    File.write(target, "# target\n  def landing\nend\n")
    server = FakePeers::LanguageServer.new
    server.definition_uri = LSP.uri_for(target)
    client = LSP::Client.new(server.connection, root_path: root)
    font = SpecFonts.family
    pane = Garnet::CodeEditor::CodePane.new(font, font, workspace_root: root)
    pane.attach_language_client(client, [".cr"])
    world = Garnet::World.new
    world.adopt(pane.entity)
    driver = Garnet::UI::TestDriver.new(pane.entity, 900_f32, 500_f32)
    buf = pane.open_file(hero).as(Garnet::CodeEditor::CodeBuffer)
    poll = -> { pane.poll; nil }
    FakePeers.wait_until(pump: poll) { server.documents.has_key?(LSP.uri_for(hero)) }
    surface = driver.refresh.accessibility.find!(&.test_id.==("code-editor-surface")).bounds
    oops = buf.text.byte_index("oops").as(Int32)
    x, y = pane.editor.point_for_byte(oops + 1).as(Tuple(Float32, Float32))

    # A plain click only moves the cursor.
    driver.pointer_click(surface.x + x + 1, surface.y + y + 4)
    pane.active_path.should eq(hero)
    server.received.includes?("textDocument/definition").should be_false

    driver.router.modifiers = Garnet::UI.primary_modifier
    driver.pointer_click(surface.x + x + 1, surface.y + y + 4)
    driver.router.modifiers = Garnet::Input::Modifiers::None
    FakePeers.wait_until(pump: poll) { pane.active_path == target }
    pane.editor.definition_modifier?.should be_false
    pane.detach_language_client(client)
    client.shutdown
  ensure
    driver.try &.close
    FileUtils.rm_rf(root) if root
  end

  it "draws diagnostics, hover, go-to-definition and merged completion in a CodePane" do
    root = temp_dir("lsp-pane")
    hero = File.join(root, "hero.cr")
    target = File.join(root, "target.cr")
    File.write(hero, "class Hero\n  def run\n    oops\n  end\nend\n")
    File.write(target, "# target\n  def landing\nend\n")
    File.write(File.join(root, "notes.md"), "# notes\n")

    server = FakePeers::LanguageServer.new
    server.definition_uri = LSP.uri_for(target)
    client = LSP::Client.new(server.connection, root_path: root)
    font = SpecFonts.family
    pane = Garnet::CodeEditor::CodePane.new(font, font, workspace_root: root)
    pane.attach_language_client(client, [".cr"])
    world = Garnet::World.new
    world.adopt(pane.entity)
    ui_root = Garnet::UI::Root.new(pane.entity)

    buf = pane.open_file(hero).as(Garnet::CodeEditor::CodeBuffer)
    pane.open_file(File.join(root, "notes.md"))
    pane.select_tab(0)
    pane.language_client_for(File.join(root, "notes.md")).should be_nil
    ui_root.layout(900_f32, 500_f32)
    poll = -> { pane.poll; nil }
    FakePeers.wait_until(pump: poll) { pane.editor.diagnostics.size == 1 }
    server.documents.keys.should eq([LSP.uri_for(hero)])

    # Inline diagnostic: byte range, gutter/status text for the cursor line.
    diag = pane.editor.diagnostics.first
    oops = buf.text.byte_index("oops").as(Int32)
    diag.start_byte.should eq(oops)
    diag.end_byte.should eq(oops + 4)
    diag.line.should eq(2)
    pane.diagnostics_for(hero).size.should eq(1)
    buf.set_cursor(oops + 1)
    pane.editor.sync_status
    pane.editor.status_text.should contain("undefined method 'oops'")
    pane.editor.status_text.should contain("1 errors")
    ui_root.layout(900_f32, 500_f32)

    # Hover: resting the pointer over a word asks the server, and the popup
    # shows the diagnostic plus the hover text.
    x, y = pane.editor.point_for_byte(oops + 1).as(Tuple(Float32, Float32))
    pane.editor.hover_at(x + 1, y + 4, Time.instant - 1.second)
    FakePeers.wait_until(pump: poll) { !pane.editor.hover_text.nil? }
    pane.editor.hover_text.should eq("def hover_line_2")
    lines = pane.editor.hover_lines
    lines.first.should eq("Error: [fake] undefined method 'oops'")
    lines.last.should eq("def hover_line_2")
    ui_root.layout(900_f32, 500_f32)

    # Completion: server items merge into the local popup.
    buf.set_cursor(buf.line_end(2))
    buf.insert("\n    re")
    pane.editor.trigger_completion(explicit: true)
    FakePeers.wait_until(pump: poll) { pane.editor.completion_items.any?(&.label.==("remote_method")) }
    pane.editor.completion_items.find(&.label.==("remote_method")).try(&.kind).should eq("fn")
    pane.editor.accept_completion(pane.editor.completion_items.index!(&.label.==("remote_method"))).should be_true
    buf.line_text(3).should eq("    remote_method")

    # Saving flushes the change, then sends didSave.
    pane.save_active.should be_true
    FakePeers.wait_until(pump: poll) { server.received.includes?("textDocument/didSave") }
    server.documents[LSP.uri_for(hero)].should contain("remote_method")
    server.received.count("textDocument/didChange").should be >= 1

    # Go to definition (F12) opens the target file at the location.
    pane.editor.go_to_definition.should be_true
    FakePeers.wait_until(pump: poll) { pane.active_path == target }
    landed = pane.active_buffer.as(Garnet::CodeEditor::CodeBuffer)
    landed.cursor.should eq(landed.line_start(1) + 2)
    ui_root.layout(900_f32, 500_f32)

    # Closing a tab closes the document on the server.
    pane.close_tab(0)
    FakePeers.wait_until(pump: poll) { server.received.includes?("textDocument/didClose") }
    pane.detach_language_client(client)
    client.shutdown
  ensure
    ui_root.try &.close
    FileUtils.rm_rf(root) if root
  end

  it "reports diagnostics from a real crystalline when it is installed" do
    crystalline = Process.find_executable("crystalline")
    unless crystalline
      # CI runs without crystalline; the fake server specs cover the client.
      crystalline.should be_nil
      next
    end
    root = temp_dir("crystalline")
    file = File.join(root, "broken.cr")
    File.write(file, "x : Int32 = \"not a number\"\n")
    # crystalline compiles the project's shard.yml targets.
    File.write(File.join(root, "shard.yml"), "name: broken\nversion: 0.1.0\ntargets:\n  broken:\n    main: broken.cr\n")
    env = {"CRYSTAL_PATH" => ENV["CRYSTAL_PATH"]? || `crystal env CRYSTAL_PATH`.strip}
    client = LSP::Client.spawn(crystalline, root_path: root, env: env)
    uri = LSP.uri_for(file)
    client.did_open(uri, "crystal", File.read(file))
    client.did_save(uri, File.read(file))
    FakePeers.wait_until(timeout: 120.seconds, pump: pump(client)) { client.exited? || !client.diagnostics(uri).empty? }
    client.failure.should be_nil
    client.diagnostics(uri).map(&.message).should contain("type must be Int32, not String")
    client.shutdown
    FakePeers.wait_until(timeout: 10.seconds, pump: pump(client)) { client.exited? }
  ensure
    FileUtils.rm_rf(root) if root
  end
end

describe "Language server document sync" do
  it "uses the previous end position after negotiating encoding, even for queued edits" do
    {"utf-16" => 3, "utf-8" => 5}.each do |encoding, units|
      server = FakePeers::LanguageServer.new
      server.sync_kind = 2
      server.position_encoding = encoding
      client = LSP::Client.new(server.connection, root_path: Dir.tempdir)
      uri = LSP.uri_for(File.join(Dir.tempdir, "draft.slang"))
      client.did_open(uri, "slang", "first\n🚤x")
      client.did_change(uri, "new\n\n")
      client.did_change(uri, "done")
      FakePeers.wait_until(pump: pump(client)) { server.changes.size == 2 }
      server.changes[0]["range"]["start"].should eq(JSON.parse(%({"line":0,"character":0})))
      server.changes[0]["range"]["end"].should eq(JSON.parse(%({"line":1,"character":#{units}})))
      server.changes[1]["range"]["end"].should eq(JSON.parse(%({"line":2,"character":0})))
      client.rpc.connection.close
    end
  end
end
