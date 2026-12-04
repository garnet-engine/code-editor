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

    # Verify FileNavigator marks binary rows non-interactive
    world = Garnet::World.new
    world.adopt(nav.entity)
    ui_root = Garnet::UI::Root.new(nav.entity)
    frame = ui_root.layout(260_f32, 400_f32)
    bin_row = frame.find(test_id: "file-nav:blob.bin").first
    png_row = frame.find(test_id: "file-nav:sprite.png").first
    bin_row[Garnet::UI::Interactive]?.should be_nil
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
end
