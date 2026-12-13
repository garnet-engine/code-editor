require "spec"
require "file_utils"
require "garnet-ui/testing"
require "./support/fonts"
require "./support/fake_peers"

private alias DAP = Garnet::CodeEditor::DAP

private def source_file(tag : String) : Tuple(String, String)
  dir = File.join(Dir.tempdir, "garnet-#{tag}-#{Random::Secure.hex(6)}")
  Dir.mkdir_p(dir)
  path = File.join(dir, "systems.cr")
  File.write(path, (1..20).map { |number| "line_#{number} = #{number}" }.join('\n') + "\n")
  {dir, path}
end

describe Garnet::CodeEditor::BreakpointStore do
  it "toggles breakpoints per file and tracks changed files by revision" do
    store = Garnet::CodeEditor::BreakpointStore.new
    # The store keys files by expanded path (`D:\tmp\a.cr` on Windows).
    a = File.expand_path("/tmp/a.cr")
    b = File.expand_path("/tmp/b.cr")
    store.toggle(a, 3).should be_true
    store.toggle(a, 1).should be_true
    store.lines(a).should eq([1, 3])
    mark = store.revision
    store.toggle(a, 3).should be_false
    store.add(b, 9)
    store.add(b, 9)
    store.changed_since(mark).sort.should eq([a, b].sort)
    store.size.should eq(2)
    store.includes?(b, 9).should be_true
    mark = store.revision
    store.clear
    store.paths.should be_empty
    store.changed_since(mark).sort.should eq([a, b].sort)
  end
end

describe Garnet::CodeEditor::DAP do
  it "finds lldb-dap or reports none" do
    found = DAP.find_lldb_dap
    found.try { |path| File::Info.executable?(path).should be_true }
  end

  it "attaches, configures breakpoints, stops, steps and reads variables" do
    dir, path = source_file("dap-session")
    adapter = FakePeers::DebugAdapter.new(path)
    store = Garnet::CodeEditor::BreakpointStore.new
    store.add(path, 7)
    session = DAP::Session.new(adapter.connection, breakpoints: store)
    session.state.should eq(DAP::Session::State::Initializing)
    session.attach(4242)
    pump = -> { session.poll; nil }
    FakePeers.wait_until(pump: pump) { session.stopped? && !session.variables(1100).nil? }

    adapter.commands.first(5).should eq(["initialize", "attach", "setBreakpoints", "setExceptionBreakpoints", "configurationDone"])
    adapter.attach_args.try(&.["pid"]).should eq(JSON::Any.new(4242_i64))
    adapter.breakpoint_lines[path].should eq([7])
    session.verified_breakpoints(path).map(&.verified).should eq([true])
    session.stop_reason.should eq("breakpoint")
    session.stop_count.should eq(1)
    session.frames.map(&.name).should eq(["Game#update", "main"])
    session.stopped_location.should eq({path, 7})
    session.scopes.map(&.name).should eq(["Locals", "Registers"])
    session.variables(1100).try(&.map(&.name)).should eq(["hero", "dt"])
    session.variables(1100).try(&.first.expandable?).should be_true
    session.output.map(&.text).should contain("attached\n")

    # Children load lazily.
    session.variables(5000).should be_nil
    FakePeers.wait_until(pump: pump) { !session.variables(5000).nil? }
    session.variables(5000).try(&.first.value).should eq("42")

    # Breakpoint edits while attached go out on the next poll.
    store.add(path, 9)
    FakePeers.wait_until(pump: pump) { adapter.breakpoint_lines[path] == [7, 9] }

    session.step_over
    session.running?.should be_true
    FakePeers.wait_until(pump: pump) { session.stop_count == 2 && !session.frames.empty? }
    session.stop_reason.should eq("step")
    session.stopped_location.should eq({path, 8})

    session.select_frame(1)
    FakePeers.wait_until(pump: pump) { !session.variables(1101).nil? }
    session.variables(1101).try(&.map(&.name)).should eq(["argc"])
    session.stopped_location.should eq({path, 3})

    session.step_in
    FakePeers.wait_until(pump: pump) { session.stop_count == 3 }
    session.step_out
    FakePeers.wait_until(pump: pump) { session.stop_count == 4 }

    session.resume
    FakePeers.wait_until(pump: pump) { adapter.commands.includes?("continue") && session.running? }
    session.stopped_location.should be_nil
    session.pause
    FakePeers.wait_until(pump: pump) { session.stopped? }
    session.stop_reason.should eq("pause")

    session.disconnect
    FakePeers.wait_until(pump: pump) { session.ended? }
    session.failure.should be_nil
    adapter.commands.last.should eq("disconnect")
  ensure
    FileUtils.rm_rf(dir) if dir
  end

  it "makes disconnect the final request even when a stack reply is still in flight" do
    dir, path = source_file("dap-disconnect")
    adapter = FakePeers::DebugAdapter.new(path)
    store = Garnet::CodeEditor::BreakpointStore.new
    store.add(path, 7)
    session = DAP::Session.new(adapter.connection, breakpoints: store)
    session.attach(4242)
    pump = -> { session.poll; nil }
    FakePeers.wait_until(pump: pump) { session.stopped? }
    session.endpoint.pending.values.map(&.command).should contain("stackTrace")

    session.disconnect
    session.state.disconnecting?.should be_true
    session.disconnect
    store.add(path, 9)
    FakePeers.wait_until(pump: pump) { session.ended? && adapter.connection.ended? }
    adapter.commands.count("disconnect").should eq(1)
    adapter.commands.last.should eq("disconnect")
    adapter.commands.should_not contain("scopes")
    adapter.breakpoint_lines[path].should eq([7])
    session.frames.should be_empty
    session.failure.should be_nil
  ensure
    FileUtils.rm_rf(dir) if dir
  end

  it "ends the session when the adapter dies" do
    conn = Garnet::CodeEditor::RPC::Connection.spawn("sh", ["-c", "read line; exit 2"])
    session = DAP::Session.new(conn)
    session.attach(1)
    FakePeers.wait_until(pump: -> { session.poll; nil }) { session.ended? }
    session.failure.should_not be_nil
  end

  it "toggles gutter breakpoints, follows the execution line and drives the DebugPanel" do
    dir, path = source_file("dap-ui")
    font = SpecFonts.family
    pane = Garnet::CodeEditor::CodePane.new(font, font, workspace_root: dir)
    panel = Garnet::CodeEditor::DebugPanel.new(font)
    root = Garnet::UI::Widgets.panel(Garnet::UI::Style.new(
      layout: Garnet::Layout::Style.new(direction: :row, grow: 1_f32)))
    root << pane.entity
    root << panel.entity
    world = Garnet::World.new
    world.adopt(root)
    driver = Garnet::UI::TestDriver.new(root, 1400_f32, 700_f32)
    pane.open_file(path)
    panel.status_text.should eq("Not debugging")

    # Click the gutter on the seventh line to toggle a breakpoint.
    surface = driver.refresh.accessibility.find!(&.test_id.==("code-editor-surface")).bounds
    gutter_y = surface.y + 8_f32 + 6 * 20_f32 + 10_f32
    driver.pointer_click(surface.x + 6_f32, gutter_y)
    pane.breakpoints.lines(path).should eq([7])
    driver.pointer_click(surface.x + 6_f32, gutter_y + 1_f32)
    pane.breakpoints.lines(path).should be_empty
    driver.pointer_click(surface.x + 6_f32, gutter_y + 2_f32)
    pane.breakpoints.lines(path).should eq([7])
    pane.active_buffer.try(&.cursor).should eq(0)

    adapter = FakePeers::DebugAdapter.new(path)
    session = DAP::Session.new(adapter.connection, breakpoints: pane.breakpoints)
    pane.debug_session = session
    panel.session = session
    session.attach(77)
    frame_pump = -> { pane.poll; panel.refresh; nil }
    FakePeers.wait_until(pump: frame_pump) { session.stopped? && !session.variables(1100).nil? }
    frame_pump.call

    pane.active_path.should eq(path)
    pane.editor.execution_line.should eq(6)
    pane.active_buffer.try(&.cursor_line_col).try(&.[0]).should eq(6)
    panel.status_text.should eq("Paused (breakpoint)")
    ids = driver.refresh.accessibility.compact_map(&.test_id)
    ids.should contain("debug-frame:0")
    ids.should contain("debug-var:Locals/hero")
    ids.should contain("debug-var:Locals/dt")

    driver.click(test_id: "debug-var:Locals/hero")
    panel.expanded.should contain("Locals/hero")
    FakePeers.wait_until(pump: frame_pump) { driver.refresh.accessibility.any?(&.test_id.==("debug-var:Locals/hero/hp")) }

    driver.click(test_id: "debug-frame:1")
    FakePeers.wait_until(pump: frame_pump) { driver.refresh.accessibility.any?(&.test_id.==("debug-var:Locals/argc")) }
    pane.editor.execution_line.should eq(2)

    driver.click(test_id: "debug:step-over")
    FakePeers.wait_until(pump: frame_pump) { session.stop_count == 2 && !session.frames.empty? }
    frame_pump.call
    pane.editor.execution_line.should eq(7)

    driver.click(test_id: "debug:continue")
    FakePeers.wait_until(pump: frame_pump) { session.running? }
    frame_pump.call
    pane.editor.execution_line.should be_nil
    panel.status_text.should eq("Running")

    driver.click(test_id: "debug:pause")
    FakePeers.wait_until(pump: frame_pump) { session.stopped? }

    driver.click(test_id: "debug:detach")
    FakePeers.wait_until(pump: frame_pump) { session.ended? }
    panel.status_text.should eq("Detached")
    pane.detach_debugger
    pane.debug_session.should be_nil
  ensure
    driver.try &.close
    FileUtils.rm_rf(dir) if dir
  end

  it "sends each breakpoint's statement column so lldb skips cold branches of the line" do
    path = File.tempname("garnet-columns", ".cr")
    File.write(path, "class Spin\n  def update\n    @angle += 1\n\n  end\nend\n")
    Garnet::CodeEditor::DAP::Session.statement_columns(path, [3, 4, 1, 99]).should eq([5, nil, 1, nil])
    Garnet::CodeEditor::DAP::Session.statement_columns("/nonexistent/file.cr", [1]).should eq([nil] of Int32?)
  ensure
    path.try { |file| File.delete?(file) }
  end
end
