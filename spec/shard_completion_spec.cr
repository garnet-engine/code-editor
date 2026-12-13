require "spec"
require "file_utils"
require "garnet-text-harfbuzz"
require "harfbuzz/testing"
require "../src/garnet-code-editor"

private def make_test_font : Garnet::Text::FontFamily
  face = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
  Garnet::Text::FontFamily.new([face.as(Garnet::Text::Font)])
end

private def with_temp_project(&)
  dir = File.join(Dir.tempdir, "garnet-shard-completion-#{Process.pid}-#{Random.rand(1_000_000)}")
  Dir.mkdir_p(dir)
  begin
    yield dir
  ensure
    FileUtils.rm_rf(dir)
  end
end

describe Garnet::CodeEditor::ShardDependencies do
  it "completes require statements from shard.yml and built-in framework shards" do
    with_temp_project do |dir|
      File.write(File.join(dir, "shard.yml"), <<-YAML)
        name: demo
        version: 0.1.0
        dependencies:
          my-custom-shard:
            github: acme/my-custom-shard
        YAML

      engine = Garnet::CodeEditor::AutocompleteEngine.new(dir)

      # Trigger immediately after `require "`
      buf = Garnet::CodeEditor::CodeBuffer.new(%(require "), path: File.join(dir, "main.cr"))
      buf.set_cursor(buf.text.bytesize)
      start, items = engine.complete(buf, explicit: false, limit: 20)
      start.should eq(9)
      items.any? { |item| item.label == "my-custom-shard" && item.detail == "shard.yml" && item.builtin_shard.nil? }.should be_true
      items.any? { |item| item.label == "garnet-audio" && item.builtin_shard == "garnet-audio" }.should be_true

      # Filter by prefix including hyphen
      buf2 = Garnet::CodeEditor::CodeBuffer.new(%(require "garnet-aud), path: File.join(dir, "main.cr"))
      buf2.set_cursor(buf2.text.bytesize)
      start2, items2 = engine.complete(buf2, explicit: false)
      start2.should eq(9)
      items2.first.label.should eq("garnet-audio")
      items2.first.builtin_shard.should eq("garnet-audio")

      # Does not complete relative paths
      buf3 = Garnet::CodeEditor::CodeBuffer.new(%(require "./hel), path: File.join(dir, "main.cr"))
      buf3.set_cursor(buf3.text.bytesize)
      _, items3 = engine.complete(buf3, explicit: false)
      items3.should be_empty
    end
  end

  it "inserts missing built-in dependencies into shard.yml while preserving comments and sections" do
    with_temp_project do |dir|
      shard_yml = File.join(dir, "shard.yml")
      File.write(shard_yml, <<-YAML)
        # Keep this comment
        name: demo
        version: 0.1.0
        crystalline:
          main: desktop.cr
        YAML

      # Adds new `dependencies:` section when absent
      Garnet::CodeEditor::ShardDependencies.ensure_dependency(dir, "garnet-audio").should be_true
      content = File.read(shard_yml)
      content.should contain("# Keep this comment")
      content.should contain("crystalline:\n  main: desktop.cr")
      content.should contain("dependencies:\n  garnet-audio:\n    github: garnet-engine/audio\n")

      # Does not duplicate an existing dependency
      Garnet::CodeEditor::ShardDependencies.ensure_dependency(dir, "garnet-audio").should be_false

      # Appends cleanly into existing `dependencies:` section
      Garnet::CodeEditor::ShardDependencies.ensure_dependency(dir, "garnet-spine").should be_true
      updated = File.read(shard_yml)
      parsed = YAML.parse(updated)
      parsed["dependencies"]["garnet-audio"]["github"].as_s.should eq("garnet-engine/audio")
      parsed["dependencies"]["garnet-spine"]["github"].as_s.should eq("garnet-engine/spine")
    end
  end

  it "expands inline empty dependencies: {} cleanly" do
    result = Garnet::CodeEditor::ShardDependencies.insert_dependency_yaml(
      "name: demo\ndependencies: {}\n",
      "garnet-ui",
      "garnet-engine/ui"
    )
    parsed = YAML.parse(result)
    parsed["dependencies"]["garnet-ui"]["github"].as_s.should eq("garnet-engine/ui")
  end

  it "auto-adds built-in shard to shard.yml and reloads open shard.yml tab on completion accept" do
    with_temp_project do |dir|
      shard_yml = File.join(dir, "shard.yml")
      main_cr = File.join(dir, "main.cr")
      File.write(shard_yml, "name: demo\nversion: 0.1.0\n")
      File.write(main_cr, "")

      font = make_test_font
      pane = Garnet::CodeEditor::CodePane.new(font, font, workspace_root: dir)
      added = [] of String
      pane.on_shard_added = ->(name : String) { added << name; nil }

      pane.open_file(shard_yml)
      pane.open_file(main_cr)

      pane.editor.insert_text(%(require "garnet-aud))
      pane.editor.completion_open?.should be_true
      pane.editor.completion_items.first.label.should eq("garnet-audio")

      pane.editor.accept_completion(0).should be_true
      pane.active_buffer.try(&.text).should eq(%(require "garnet-audio"))
      added.should eq(["garnet-audio"])

      # Both disk and the open shard.yml tab now contain garnet-audio
      File.read(shard_yml).should contain("garnet-audio:")
      pane.tabs.first.as(Garnet::CodeEditor::CodeBuffer).text.should contain("garnet-audio:")
    end
  end

  it "highlights .material files using the JSON Tree-Sitter grammar" do
    buf = Garnet::CodeEditor::CodeBuffer.new(%({"version": 1, "value": {"double_sided": false}}), path: "wood.material")
    buf.language.try(&.id).should eq("json")
    buf.language_name.should eq("JSON")
  end

  it "auto-detects new files in open FileNavigator directories without a manual refresh" do
    with_temp_project do |dir|
      File.write(File.join(dir, "existing.cr"), "puts 1\n")
      font = make_test_font
      nav = Garnet::CodeEditor::FileNavigator.new(dir, font)

      # No change yet
      nav.poll_watched_directories(force: true).should be_false

      # Adding a new file in the open directory triggers an automatic rebuild
      File.write(File.join(dir, "newly_added.cr"), "puts 2\n")
      nav.poll_watched_directories(force: true).should be_true
      nav.poll_watched_directories(force: true).should be_false
    end
  end

  it "supports file tree create, rename, duplicate, and delete while keeping open tabs in sync" do
    with_temp_project do |dir|
      font = make_test_font
      pane = Garnet::CodeEditor::CodePane.new(font, font, workspace_root: dir)
      nav = Garnet::CodeEditor::FileNavigator.new(dir, font)
      nav.on_open_file = ->(path : String) { pane.open_file(path); nil }
      nav.on_rename_path = ->(old_p : String, new_p : String) { pane.update_renamed_path(old_p, new_p); nil }
      nav.on_delete_path = ->(deleted : String) { pane.close_paths_under(deleted); nil }

      # Create folder & file via inline prompts
      nav.begin_new_folder(dir)
      nav.inline_field_text = "helpers"
      nav.commit_inline.should be_true
      helpers_dir = File.join(dir, "helpers")
      Dir.exists?(helpers_dir).should be_true

      nav.begin_new_file(helpers_dir)
      nav.inline_field_text = "math.cr"
      nav.commit_inline.should be_true
      math_cr = File.join(helpers_dir, "math.cr")
      File.file?(math_cr).should be_true
      pane.tabs.size.should eq(1)

      # Duplicate file
      copy_path = nav.duplicate_file(math_cr)
      copy_path.should eq(File.join(helpers_dir, "math_copy.cr"))
      File.file?(File.join(helpers_dir, "math_copy.cr")).should be_true

      # Rename open file and verify tab updates
      nav.begin_rename(math_cr)
      nav.inline_field_text = "geometry.cr"
      nav.commit_inline.should be_true
      geom_cr = File.join(helpers_dir, "geometry.cr")
      File.file?(geom_cr).should be_true
      pane.tabs.any? { |tab| tab.display_name == "geometry.cr" }.should be_true

      # Renaming a folder also moves the selection and every open child.
      nav.active_path = geom_cr
      nav.begin_rename(helpers_dir)
      nav.inline_field_text = "math"
      nav.commit_inline.should be_true
      renamed = File.join(dir, "math")
      nav.active_path.should eq(File.join(renamed, "geometry.cr"))
      pane.tabs.compact_map(&.path).sort!.should eq([File.join(renamed, "geometry.cr"), File.join(renamed, "math_copy.cr")])

      # A similarly named sibling stays open when the folder is deleted.
      sibling = File.join(dir, "math_extra.cr")
      File.write(sibling, "puts 1")
      pane.open_file(sibling)
      nav.delete_entry(renamed).should be_true
      Dir.exists?(renamed).should be_false
      nav.active_path.should be_nil
      pane.tabs.map(&.path).should eq([sibling])
    end
  end
end
