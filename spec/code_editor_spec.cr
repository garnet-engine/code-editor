require "spec"
require "file_utils"
require "garnet-text-harfbuzz"
require "harfbuzz/testing"
require "../src/garnet-code-editor"

private def test_font_family : Garnet::Text::FontFamily
  font = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
  Garnet::Text::FontFamily.new([font.as(Garnet::Text::Font)])
end

describe Garnet::CodeEditor do
  it "highlights a read-only snippet with the pane's code font, syntax theme and language aliases" do
    font = test_font_family
    pane = Garnet::CodeEditor::CodePane.new(font, test_font_family)
    active = pane.open_buffer(Garnet::CodeEditor::CodeBuffer.new("untouched"))
    source = "class Boat\n  NAME = \"海\" # name\nend"
    label = pane.snippet(source, "cr")
    label.fonts.regular.should be(font)
    label.plain_text.should eq(source)
    label.spans.find! { |s| s.text == "class" }.style.color.should eq(pane.editor.theme.color_for("keyword"))
    label.spans.find! { |s| s.text == "Boat" }.style.color.should eq(pane.editor.theme.color_for("type"))
    label.spans.find! { |s| s.text == "# name" }.style.color.should eq(pane.editor.theme.color_for("comment"))
    label.drawing(260_f32).empty?.should be_false
    pane.active_buffer.should be(active)
    pane.buffers.should eq([active])
    pane.dirty?.should be_false
  end

  it "displays untagged or unsupported code literally and handles unfinished input" do
    pane = Garnet::CodeEditor::CodePane.new(test_font_family)
    source = "a\r\n\t**b**"
    {nil, "unknown"}.each do |language|
      label = pane.snippet(source, language)
      label.plain_text.should eq("a\n  **b**")
      label.color.should eq(pane.editor.theme.foreground)
    end
    pane.snippet(%({"level": "海), "json").plain_text.should eq(%({"level": "海))
    pane.snippet("", "crystal").plain_text.should be_empty
    pane.tabs.should be_empty
  end

  it "collapses the file navigator from its header and expands it from the pane" do
    dir = File.tempname("garnet-collapse")
    Dir.mkdir_p(dir)
    font = test_font_family
    nav = Garnet::CodeEditor::FileNavigator.new(dir, font, collapsible: true)
    pane = Garnet::CodeEditor::CodePane.new(font, font, workspace_root: dir, sidebar: nav.entity)
    root = Garnet::UI::Widgets.panel(Garnet::UI::Style.new(
      layout: Garnet::Layout::Style.new(direction: :row, grow: 1_f32)))
    root << nav.entity
    root << pane.entity
    Garnet::World.new.adopt(root)
    ui_root = Garnet::UI::Root.new(root)
    router = Garnet::UI::Router.new

    frame = ui_root.layout(800_f32, 400_f32)
    router.present(frame)
    frame.find(test_id: "toggle:files", label: "Expand Files").should be_empty
    router.activate(frame.find(test_id: "toggle:files", label: "Collapse Files").first).should be_true
    nav.entity[Garnet::UI::Collapsed]?.should_not be_nil

    frame = ui_root.layout(800_f32, 400_f32)
    router.present(frame)
    expand = frame.find(test_id: "toggle:files", label: "Expand Files")
    expand.size.should eq(1)
    router.activate(expand.first).should be_true
    nav.entity[Garnet::UI::Collapsed]?.should be_nil
    ui_root.layout(800_f32, 400_f32).find(test_id: "toggle:files", label: "Expand Files").should be_empty
  ensure
    router.try &.close
    ui_root.try &.close
    FileUtils.rm_rf(dir) if dir
  end

  it "edits Crystal code with incremental Tree-Sitter highlighting, undo/redo, and auto-indent" do
    buf = Garnet::CodeEditor::CodeBuffer.new("class Hero\n  def greet\n    \"hi\"\n  end\nend\n", path: "hero.cr")
    buf.language_name.should eq("Crystal")
    buf.line_count.should eq(6)
    buf.dirty?.should be_false

    # Verify Tree-Sitter highlights on lines 0..3
    spans = buf.highlights_for_lines(0, 3)
    spans.any? { |s| s.capture == "keyword" }.should be_true
    spans.any? { |s| s.capture == "type" }.should be_true
    spans.any? { |s| s.capture == "function" }.should be_true
    spans.any? { |s| s.capture == "string" }.should be_true

    # Move to end of `def greet` and test smart auto-indent on newline
    buf.set_cursor(buf.line_end(1))
    buf.newline
    buf.line_text(2).should eq("    ")
    buf.dirty?.should be_true

    # Insert code and verify undo restores cleanly
    buf.insert("puts 42")
    buf.line_text(2).should eq("    puts 42")
    buf.undo.should be_true
    buf.undo.should be_true
    buf.dirty?.should be_false
    buf.redo.should be_true
    buf.dirty?.should be_true
  end

  it "provides context-aware Crystal autocomplete and skips comments" do
    source = <<-CR
      class IslandGuide
        @lantern_count = 3

        def light_lanterns
          @lan
        end

        def demo
          # com
          "".emp
        end
      end
    CR
    buf = Garnet::CodeEditor::CodeBuffer.new(source, path: "guide.cr")
    engine = Garnet::CodeEditor::AutocompleteEngine.new

    # Instance variable completion on `@lan`
    ivar_offset = source.byte_index("@lan").not_nil! + 4
    buf.set_cursor(ivar_offset)
    _, items = engine.complete(buf, explicit: false)
    items.map(&.label).should contain("@lantern_count")

    # Member method completion on `"".emp`
    member_offset = source.byte_index(".emp").not_nil! + 4
    buf.set_cursor(member_offset)
    _, items = engine.complete(buf, explicit: false)
    items.map(&.label).should contain("empty?")

    # Suppresses auto-trigger inside comments
    comment_offset = source.byte_index("# com").not_nil! + 5
    buf.set_cursor(comment_offset)
    _, items = engine.complete(buf, explicit: false)
    items.should be_empty
  end

  it "provides GLSL autocomplete and // comment toggling for shader files" do
    glsl = Garnet::CodeEditor::CodeBuffer.new("float depth(vec2 p) {\n  return smoo\n}\n", path: "water.glsl")
    glsl.language_name.should eq("GLSL")
    glsl.set_cursor(glsl.line_end(1))
    engine = Garnet::CodeEditor::AutocompleteEngine.new
    _, items = engine.complete(glsl, explicit: false)
    items.map(&.label).should contain("smoothstep")

    glsl.toggle_comment
    glsl.line_text(1).should eq("  // return smoo")
    glsl.toggle_comment
    glsl.line_text(1).should eq("  return smoo")
  end

  it "manages multiple open file sub-tabs, editing via Router, and FileNavigator" do
    dir = File.join(Dir.tempdir, "garnet-code-editor-spec-#{Random::Secure.hex(6)}")
    Dir.mkdir_p(File.join(dir, "src"))
    file_a = File.join(dir, "src", "alpha.cr")
    file_b = File.join(dir, "config.json")
    File.write(file_a, "class Alpha\n  def run\n  end\nend\n")
    File.write(file_b, %({"name": "tideweave", "version": 1}\n))

    font = test_font_family
    pane = Garnet::CodeEditor::CodePane.new(font, font, workspace_root: dir)
    nav = Garnet::CodeEditor::FileNavigator.new(dir, font)
    nav.on_open_file = ->(p : String) { pane.open_file(p); nil }

    root = Garnet::UI::Widgets.panel(Garnet::UI::Style.new(
      layout: Garnet::Layout::Style.new(direction: :row, grow: 1_f32)))
    root << nav.entity
    root << pane.entity
    world = Garnet::World.new
    world.adopt(root)

    ui_root = Garnet::UI::Root.new(root)
    router = Garnet::UI::Router.new

    # Open both files into sub-tabs
    pane.open_file(file_a)
    pane.open_file(file_b)
    pane.buffers.size.should eq(2)
    pane.active_buffer.not_nil!.display_name.should eq("config.json")

    # Switch back to alpha.cr via sub-tab button
    frame = ui_root.layout(1000_f32, 600_f32)
    router.present(frame)
    tab0 = frame.find(test_id: "code-tab:0").first
    router.activate(tab0).should be_true
    pane.active_buffer.not_nil!.display_name.should eq("alpha.cr")

    # Focus code editor surface and type + trigger autocomplete + save
    frame = ui_root.layout(1000_f32, 600_f32)
    router.present(frame)
    router.focus_entity(pane.editor.editor_surface).should be_true
    router.editing_text?.should be_true
    pane.active_buffer.not_nil!.set_cursor(pane.active_buffer.not_nil!.line_end(1))
    router.text_command(:newline).should be_true
    router.text_input("cl").should be_true
    pane.editor.completion_open?.should be_true
    router.tab.should be_true
    pane.editor.completion_open?.should be_false
    router.text_command(:save).should be_true
    pane.active_buffer.not_nil!.dirty?.should be_false
    File.read(file_a).should_not eq("class Alpha\n  def run\n  end\nend\n")

    # Close first tab and verify second tab becomes active
    pane.close_tab(0)
    pane.buffers.size.should eq(1)
    pane.active_buffer.not_nil!.display_name.should eq("config.json")
  ensure
    router.try &.close
    ui_root.try &.close
    FileUtils.rm_rf(dir) if dir && Dir.exists?(dir)
  end

  it "blocks non-textual binary files and previews image files in sub-tabs" do
    dir = File.join(Dir.tempdir, "garnet-code-preview-spec-#{Random::Secure.hex(6)}")
    Dir.mkdir_p(dir)
    bin_path = File.join(dir, "blob.bin")
    extless_bin = File.join(dir, "native_exec")
    png_path = File.join(dir, "sprite.png")
    cr_path = File.join(dir, "app.cr")
    File.write(bin_path, Bytes[0x7f, 0x45, 0x4c, 0x46, 0x00, 0x01])
    File.write(extless_bin, Bytes[0xcf, 0xfa, 0xed, 0xfe, 0x00, 0x00])
    File.write(png_path, Bytes[0x89, 0x50, 0x4e, 0x47])
    File.write(cr_path, "puts 1\n")

    Garnet::CodeEditor::FileKind.classify(bin_path).should eq(Garnet::CodeEditor::FileKind::Binary)
    Garnet::CodeEditor::FileKind.classify(extless_bin).should eq(Garnet::CodeEditor::FileKind::Binary)
    Garnet::CodeEditor::FileKind.classify(png_path).should eq(Garnet::CodeEditor::FileKind::Image)
    Garnet::CodeEditor::FileKind.classify(cr_path).should eq(Garnet::CodeEditor::FileKind::Text)

    font = test_font_family
    stub_tex = Garnet::Graphics::Texture.new(Garnet::Graphics::Image.new(32, 32, Bytes.new(32 * 32 * 4, 255_u8)))
    pane = Garnet::CodeEditor::CodePane.new(font, font, workspace_root: dir,
      image_loader: ->(_p : String) : Garnet::Graphics::Texture? { stub_tex })
    nav = Garnet::CodeEditor::FileNavigator.new(dir, font)

    # Binary files are refused by CodePane and non-interactive in FileNavigator
    pane.open_file(bin_path).should be_nil
    pane.open_file(extless_bin).should be_nil
    pane.tabs.should be_empty

    # Image files open in an ImageTab preview
    opened = pane.open_file(png_path)
    opened.should be_a(Garnet::CodeEditor::ImageTab)
    pane.active_image.not_nil!.display_name.should eq("sprite.png")
    pane.active_buffer.should be_nil

    # Text file opens alongside the image preview sub-tab
    pane.open_file(cr_path).should be_a(Garnet::CodeEditor::CodeBuffer)
    pane.tabs.size.should eq(2)
    pane.active_buffer.not_nil!.display_name.should eq("app.cr")

    # Verify FileNavigator keeps binary rows non-openable (no hand cursor) while supporting context menus
    world = Garnet::World.new
    world.adopt(nav.entity)
    ui_root = Garnet::UI::Root.new(nav.entity)
    frame = ui_root.layout(260_f32, 400_f32)
    bin_row = frame.find(test_id: "file-nav:blob.bin").first
    png_row = frame.find(test_id: "file-nav:sprite.png").first
    bin_row[Garnet::UI::CursorHint]?.should be_nil
    png_row[Garnet::UI::CursorHint]?.should_not be_nil
    png_row[Garnet::UI::Interactive]?.should_not be_nil
  ensure
    ui_root.try &.close
    FileUtils.rm_rf(dir) if dir && Dir.exists?(dir)
  end

  it "shows the dirty dot only for unsaved tabs and prompts before discarding changes on close" do
    dir = File.join(Dir.tempdir, "garnet-code-unsaved-spec-#{Random::Secure.hex(6)}")
    Dir.mkdir_p(dir)
    file_a = File.join(dir, "a.cr")
    file_b = File.join(dir, "b.cr")
    File.write(file_a, "x = 1\n")
    File.write(file_b, "y = 2\n")

    font = test_font_family
    root = Garnet::UI::Widgets.panel(Garnet::UI::Style.new(layout: Garnet::Layout::Style.new(grow: 1_f32)))
    pane = Garnet::CodeEditor::CodePane.new(font, font, workspace_root: dir)
    pane.attach_overlay_root(root)
    root << pane.entity
    world = Garnet::World.new
    world.adopt(root)
    ui_root = Garnet::UI::Root.new(root)
    router = Garnet::UI::Router.new

    pane.open_file(file_a)
    pane.open_file(file_b)

    # Clean tabs have NO dirty dot
    frame = ui_root.layout(900_f32, 600_f32)
    frame.find(test_id: "code-tab-dirty:0").should be_empty
    frame.find(test_id: "code-tab-dirty:1").should be_empty

    # Edit b.cr -> dirty dot appears only on tab 1
    router.present(frame)
    router.focus_entity(pane.editor.editor_surface).should be_true
    router.text_input("# edit\n").should be_true
    frame = ui_root.layout(900_f32, 600_f32)
    frame.find(test_id: "code-tab-dirty:0").should be_empty
    frame.find(test_id: "code-tab-dirty:1").size.should eq(1)

    # Clicking close on dirty tab opens confirm dialog without closing
    router.present(frame)
    router.activate(frame.find(test_id: "code-tab-close:1").first).should be_true
    pane.confirm_open?.should be_true
    pane.tabs.size.should eq(2)

    # Cancel keeps tab open
    frame = ui_root.layout(900_f32, 600_f32)
    router.present(frame)
    router.activate(frame.find(test_id: "unsaved-cancel").first).should be_true
    pane.confirm_open?.should be_false
    pane.tabs.size.should eq(2)

    # Clicking close then Save & Close saves to disk and closes tab
    frame = ui_root.layout(900_f32, 600_f32)
    router.present(frame)
    router.activate(frame.find(test_id: "code-tab-close:1").first).should be_true
    frame = ui_root.layout(900_f32, 600_f32)
    router.present(frame)
    router.activate(frame.find(test_id: "unsaved-save").first).should be_true
    pane.confirm_open?.should be_false
    pane.tabs.size.should eq(1)
    File.read(file_b).should contain("# edit")

    # Edit a.cr, click close, then Discard -> closes without writing changes
    frame = ui_root.layout(900_f32, 600_f32)
    router.present(frame)
    router.focus_entity(pane.editor.editor_surface).should be_true
    router.text_input("# discarded\n").should be_true
    frame = ui_root.layout(900_f32, 600_f32)
    router.present(frame)
    router.activate(frame.find(test_id: "code-tab-close:0").first).should be_true
    frame = ui_root.layout(900_f32, 600_f32)
    router.present(frame)
    router.activate(frame.find(test_id: "unsaved-discard").first).should be_true
    pane.tabs.should be_empty
    File.read(file_a).should eq("x = 1\n")
  ensure
    router.try &.close
    ui_root.try &.close
    FileUtils.rm_rf(dir) if dir && Dir.exists?(dir)
  end

  it "renders multi-line syntax spans (block comments, heredocs, markdown) without overflow" do
    dir = File.join(Dir.tempdir, "garnet-code-multiline-spec-#{Random::Secure.hex(6)}")
    Dir.mkdir_p(dir)
    glsl_path = File.join(dir, "shader.glsl")
    cr_path = File.join(dir, "doc.cr")
    File.write(glsl_path, "/*\n * Multi-line\n * block comment\n */\nvoid main() {}\n")
    File.write(cr_path, "text = <<-TEXT\n  line one\n  line two\nTEXT\n")

    font = test_font_family
    pane = Garnet::CodeEditor::CodePane.new(font, font, workspace_root: dir)
    world = Garnet::World.new
    world.adopt(pane.entity)
    ui_root = Garnet::UI::Root.new(pane.entity)

    pane.open_file(glsl_path)
    ui_root.layout(800_f32, 400_f32)

    pane.open_file(cr_path)
    ui_root.layout(800_f32, 400_f32)
  ensure
    ui_root.try &.close
    FileUtils.rm_rf(dir) if dir && Dir.exists?(dir)
  end

  it "toggles word wrap, parses Ameba and JSON lint issues, and drives the tabbed diagnostics sidebar" do
    dir = File.join(Dir.tempdir, "garnet-code-diag-spec-#{Random::Secure.hex(6)}")
    Dir.mkdir_p(dir)
    json_path = File.join(dir, "broken.json")
    File.write(json_path, "{\n  \"key\": \"value\"\n  \"missing_comma\": true\n}\n")

    # 1. Verify Ameba JSON parser maps severities, 1-based locations, and rule names.
    ameba_json = <<-JSON
      {"sources":[{"path":"hero.cr","issues":[
        {"rule_name":"Lint/UselessAssign","severity":"Warning","message":"Useless assignment to variable `x`","location":{"line":4,"column":3},"end_location":{"line":4,"column":4}},
        {"rule_name":"Lint/Syntax","severity":"Error","message":"unexpected token","location":{"line":8,"column":1},"end_location":{"line":null,"column":null}}
      ]}]}
    JSON
    parsed = Garnet::CodeEditor::CodeLinter.parse_ameba_json(ameba_json, dir)
    hero_diags = parsed[File.expand_path("hero.cr", dir)]
    hero_diags.size.should eq(2)
    hero_diags[0].severity.should eq(Garnet::CodeEditor::LSP::Severity::Warning)
    hero_diags[0].range.start.line.should eq(3)
    hero_diags[0].range.start.character.should eq(2)
    hero_diags[0].source.should eq("ameba")
    hero_diags[1].severity.should eq(Garnet::CodeEditor::LSP::Severity::Error)

    # 2. Verify JSON syntax linter produces a syntax error diagnostic.
    json_diags = Garnet::CodeEditor::CodeLinter.lint_json(File.read(json_path))
    json_diags.size.should eq(1)
    json_diags.first.severity.should eq(Garnet::CodeEditor::LSP::Severity::Error)
    json_diags.first.source.should eq("json")

    # 3. Mount CodePane + CodeSidePanel (Diagnostics tab) and drive status controls via UI::Router.
    font = test_font_family
    pane = Garnet::CodeEditor::CodePane.new(font, font, workspace_root: dir)
    pane.linter.ameba_command = nil # keep test deterministic & instant with JSON linting
    pane.linter.crystal_command = nil
    side = Garnet::CodeEditor::CodeSidePanel.new(font)
    diag_panel = Garnet::CodeEditor::DiagnosticsPanel.new(pane, font, workspace_root: dir,
      on_badge_change: ->(badge : String?) { side.set_tab_badge("diagnostics", badge) })
    side.add_tab("diagnostics", "Diagnostics", diag_panel.entity)
    side.on_close = -> { pane.set_side_panel_open(false); nil }
    side.entity << Garnet::UI::Collapsed.new
    pane.right_sidebar = side.entity
    toggles = [] of Bool
    pane.on_side_panel_toggle = ->(opened : Bool) { toggles << opened; nil }
    # Restore a layout while the control tree is still a detached builder.
    pane.set_side_panel_open(true, notify: false)
    pane.side_panel_open?.should be_true
    pane.set_side_panel_open(false, notify: false)
    toggles.should be_empty

    split = Garnet::UI::Widgets.split_pane(pane.entity, side.entity, 0.72_f32, collapsed_extent: 0_f32,
      layout: Garnet::Layout::Style.new(grow: 1_f32))
    stage = Garnet::UI::Widgets.panel(Garnet::UI::Style.new(layout: Garnet::Layout::Style.new(grow: 1_f32)))
    stage << split
    pane.attach_overlay_root(stage)

    world = Garnet::World.new
    world.adopt(stage)
    ui_root = Garnet::UI::Root.new(stage)
    router = Garnet::UI::Router.new

    pane.open_file(json_path)
    long_buf = pane.open_buffer(Garnet::CodeEditor::CodeBuffer.new(
      "alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu nu xi omicron pi rho sigma tau upsilon phi chi psi omega\n",
      path: File.join(dir, "long.txt")))
    pane.poll
    diag_panel.refresh

    # Word wrap toggle via bottom-right status button wraps long line onto multiple visual rows.
    frame = ui_root.layout(420_f32, 360_f32)
    router.present(frame)
    pane.editor.word_wrap?.should be_false
    end_pt_unwrapped = pane.editor.point_for_byte(long_buf.line_end(0)).not_nil!
    router.activate(frame.find(test_id: "code-status-wrap").first).should be_true
    pane.editor.word_wrap?.should be_true
    frame = ui_root.layout(420_f32, 360_f32)
    router.present(frame)
    end_pt_wrapped = pane.editor.point_for_byte(long_buf.line_end(0)).not_nil!
    end_pt_wrapped[1].should be > end_pt_unwrapped[1]

    # Diagnostics options popover toggles inline squiggles cleanly.
    pane.editor.show_diagnostic_squiggles?.should be_true
    router.activate(frame.find(test_id: "code-status-diagnostics").first).should be_true
    frame = ui_root.layout(420_f32, 360_f32)
    router.present(frame)
    pane.diagnostics_popover_open?.should be_true
    router.activate(frame.find(test_id: "code-diag-opt:squiggles").first).should be_true
    pane.editor.show_diagnostic_squiggles?.should be_false
    pane.close_diagnostics_popover

    # Right sidebar expands from the top-right tab-bar sidebar button (matching Scenes/Assets),
    # shows Diagnostics tab & JSON error, and clicking the diagnostic row jumps back to broken.json.
    pane.side_panel_open?.should be_false
    frame = ui_root.layout(900_f32, 500_f32)
    router.present(frame)
    router.activate(frame.find(test_id: "toggle:diagnostics").first).should be_true
    pane.side_panel_open?.should be_true
    diag_panel.refresh
    frame = ui_root.layout(900_f32, 500_f32)
    router.present(frame)
    frame.find(test_id: "code-side-tab:diagnostics").size.should eq(1)
    row = frame.find(test_id: "diag-row:0").first
    router.activate(row).should be_true
    pane.active_path.try { |p| File.expand_path(p) }.should eq(File.expand_path(json_path))

    # Closing from the side panel header collapses it again.
    frame = ui_root.layout(900_f32, 500_f32)
    router.present(frame)
    router.activate(frame.find(test_id: "code-side-panel-close").first).should be_true
    pane.side_panel_open?.should be_false
    frame = ui_root.layout(900_f32, 500_f32)
    frame.find(test_id: "toggle:diagnostics").size.should eq(1)
    toggles.should eq([true, false])
  ensure
    router.try &.close
    ui_root.try &.close
    FileUtils.rm_rf(dir) if dir && Dir.exists?(dir)
  end

  it "keeps Windows diagnostic paths under the project, even when the server uses slashes" do
    root = Path.windows("D:/a/_temp/Project Files").normalize
    linter = Garnet::CodeEditor::CodeLinter
    linter.relative_subpath(root / "spin.cr", root).should eq(Path.windows("spin.cr"))
    linter.relative_subpath(Path.windows("D:/a/_temp/Project Files/src/hero.cr"), root).should eq(Path.windows("src", "hero.cr"))
    linter.relative_subpath(Path.windows("D:/a/_temp/Project Files-old/spin.cr"), root).should be_nil
    linter.relative_subpath(root / ".." / "outside.cr", root).should be_nil
    linter.relative_subpath(Path.windows("C:/a/_temp/Project Files/spin.cr"), root).should be_nil
  end

  it "filters out-of-project diagnostics, parses Crystal compiler JSON, and renders structured hover cards" do
    dir = File.join(Dir.tempdir, "garnet-code-crystal-#{Random::Secure.hex(4)}")
    Dir.mkdir_p(dir)
    app_cr = File.join(dir, "desktop.cr")
    lib_cr = File.join(dir, "lib", "dep", "foo.cr")
    garnet_cr = File.join(dir, ".garnet", "gen.cr")
    stdlib_cr = "/opt/homebrew/Cellar/crystal/1.19.1/share/crystal/src/crystal/dwarf/line_numbers.cr"
    File.write(app_cr, "x = 1\nx.no_such_method\n")

    # Project boundary filtering
    Garnet::CodeEditor::CodeLinter.in_project?(app_cr, dir).should be_true
    Garnet::CodeEditor::CodeLinter.in_project?(lib_cr, dir).should be_false
    Garnet::CodeEditor::CodeLinter.in_project?(garnet_cr, dir).should be_false
    Garnet::CodeEditor::CodeLinter.in_project?(stdlib_cr, dir).should be_false

    # Crystal compiler JSON parsing keeps project errors and discards stdlib/lib errors
    crystal_json = [
      {file: stdlib_cr, line: 489, column: 10, size: 10, message: "undefined method 'file_names' for Crystal::DWARF::LineNumbers::Sequence"},
      {file: app_cr, line: 2, column: 3, size: 14, message: "undefined method 'no_such_method' for Int32"},
    ].to_json
    parsed = Garnet::CodeEditor::CodeLinter.parse_crystal_json(crystal_json, dir)
    parsed.keys.should eq([File.expand_path(app_cr)])
    diag = parsed[File.expand_path(app_cr)].first
    diag.severity.should eq(Garnet::CodeEditor::LSP::Severity::Error)
    diag.source.should eq("crystal")
    diag.range.start.line.should eq(1)
    diag.range.start.character.should eq(2)
    diag.range.finish.character.should eq(16)
    diag.message.should contain("undefined method 'no_such_method'")

    # Structured hover card lays out and draws cleanly with diagnostics + hover text
    font = test_font_family
    pane = Garnet::CodeEditor::CodePane.new(font, font, workspace_root: dir)
    pane.linter.ameba_command = nil
    pane.linter.crystal_command = nil
    world = Garnet::World.new
    world.adopt(pane.entity)
    ui_root = Garnet::UI::Root.new(pane.entity)
    buf = pane.open_file(app_cr).as(Garnet::CodeEditor::CodeBuffer)
    err_start = buf.text.byte_index("no_such_method").not_nil!
    pane.editor.diagnostics = [
      Garnet::CodeEditor::EditorDiagnostic.new(err_start, err_start + 14, 1,
        Garnet::CodeEditor::LSP::Severity::Error,
        "undefined method 'no_such_method' for Int32 (did you mean something else in this really long wrapped diagnostic message?)",
        "crystal"),
    ]
    ui_root.layout(800_f32, 400_f32)
    pt = pane.editor.point_for_byte(err_start + 2).not_nil!
    pane.editor.hover_at(pt[0] + 1_f32, pt[1] + 4_f32, Time.instant - 1.second)
    pane.editor.take_hover_request.should_not be_nil
    pane.editor.show_hover(err_start + 2, "```crystal\ndef to_s : String\n```\nConverts the value to a string.")
    ui_root.layout(800_f32, 400_f32)
    pane.editor.hover_lines.first.should contain("undefined method 'no_such_method'")

    # Toggling word wrap pins the top visible logical line in place instead of drifting upward.
    long_line = "alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu nu xi omicron pi rho sigma tau upsilon\n"
    scroll_buf = pane.open_buffer(Garnet::CodeEditor::CodeBuffer.new(
      (0...40).map { |i| i < 20 ? "#{i}: #{long_line}" : "line_#{i}\n" }.join,
      path: File.join(dir, "scroll.txt")))
    ui_root.layout(420_f32, 240_f32)
    target_row = 22
    target_byte = scroll_buf.line_start(target_row)
    # Scroll down past target_row, then park the cursor off-screen on line 0.
    scroll_buf.set_cursor(scroll_buf.line_start(32))
    pane.editor.ensure_cursor_visible
    scroll_buf.set_cursor(0)
    pane.editor.scroll_y.should be > 100_f32
    pt_before = pane.editor.point_for_byte(target_byte).not_nil!
    pane.editor.word_wrap = true
    pt_wrapped = pane.editor.point_for_byte(target_byte).not_nil!
    (pt_wrapped[1] - pt_before[1]).abs.should be < 2_f32
    pane.editor.word_wrap = false
    pt_unwrapped = pane.editor.point_for_byte(target_byte).not_nil!
    (pt_unwrapped[1] - pt_before[1]).abs.should be < 2_f32
  ensure
    ui_root.try &.close
    FileUtils.rm_rf(dir) if dir && Dir.exists?(dir)
  end
end

describe Garnet::CodeEditor::CodePane do
  it "applies an external replacement as one undo without saving or switching tabs" do
    pane = Garnet::CodeEditor::CodePane.new(test_font_family)
    draft = pane.open_buffer(Garnet::CodeEditor::CodeBuffer.new("wave\n"))
    draft.set_cursor(0)
    draft.insert("🌊 ")
    draft.select(5, 9)
    other = pane.open_buffer(Garnet::CodeEditor::CodeBuffer.new("other"))
    original = draft.revision
    pane.replace_contents(draft, original, "éclair\r\n").should be_true
    draft.text.should eq("éclair\n")
    draft.dirty?.should be_true
    pane.active_buffer.should be(other)
    draft.undo.should be_true
    draft.text.should eq("🌊 wave\n")
    draft.selected_text.should eq("wave")
    draft.dirty?.should be_true
    draft.redo.should be_true
    draft.text.should eq("éclair\n")
    pane.select_tab(0)
    pane.replace_contents(draft, draft.revision, "same").should be_true
    rev = draft.revision
    pane.replace_contents(draft, rev, "same").should be_true
    draft.revision.should eq(rev)
  end

  it "refuses stale, closed and reopened targets" do
    pane = Garnet::CodeEditor::CodePane.new(test_font_family)
    draft = pane.open_buffer(Garnet::CodeEditor::CodeBuffer.new("old", "pilot.cr"))
    rev = draft.revision
    draft.insert("new")
    pane.replace_contents(draft, rev, "stale").should be_false
    draft.text.should eq("newold")
    pane.close_tab(0)
    new_draft = pane.open_buffer(Garnet::CodeEditor::CodeBuffer.new("old", "pilot.cr"))
    pane.replace_contents(draft, draft.revision, "lost").should be_false
    new_draft.text.should eq("old")
  end
end
