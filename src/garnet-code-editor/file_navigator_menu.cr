require "file_utils"
require "./file_navigator"

module Garnet::CodeEditor
  # Right-click context menus, inline create/rename prompts, and file-system
  # operations (New File, New Folder, Rename, Duplicate, Copy Relative Path,
  # Reveal in Finder, Delete with confirmation) for `FileNavigator`.
  class FileNavigator
    enum InlineAction
      None
      NewFile
      NewFolder
      Rename
    end

    property on_rename_path : Proc(String, String, Nil)? = nil
    property on_delete_path : Proc(String, Nil)? = nil
    property on_copy_path : Proc(String, Nil)? = nil
    property on_error : Proc(String, Nil)? = nil

    @overlay_root : Entity? = nil
    @context_menu : Entity? = nil
    @delete_dialog : Entity? = nil
    @delete_body : Entity? = nil
    @inline_action : InlineAction = InlineAction::None
    @inline_target : String? = nil
    @inline_field : U::TextField? = nil

    # Mounts context menus and delete confirmation dialogs on the top-level UI stage.
    def attach_overlay_root(root : Entity) : Nil
      @overlay_root = root
    end

    def close_context_menu : Nil
      if menu = @context_menu
        menu.kill! unless menu.dead?
      end
      @context_menu = nil
    end

    def begin_new_file(directory : String = @root_dir) : Nil
      close_context_menu
      dir = File.expand_path(directory)
      @expanded.add(dir)
      @inline_action = InlineAction::NewFile
      @inline_target = dir
      @inline_field = U::TextField.new("", @font, 12.5_f32)
      rebuild
    end

    def begin_new_folder(directory : String = @root_dir) : Nil
      close_context_menu
      dir = File.expand_path(directory)
      @expanded.add(dir)
      @inline_action = InlineAction::NewFolder
      @inline_target = dir
      @inline_field = U::TextField.new("", @font, 12.5_f32)
      rebuild
    end

    def begin_rename(path : String) : Nil
      close_context_menu
      norm = File.expand_path(path)
      return if norm == @root_dir
      @inline_action = InlineAction::Rename
      @inline_target = norm
      @inline_field = U::TextField.new(File.basename(norm), @font, 12.5_f32)
      rebuild
    end

    def cancel_inline : Nil
      return if @inline_action.none?
      @inline_action = InlineAction::None
      @inline_target = nil
      @inline_field = nil
      rebuild
    end

    # Sets the text of the active inline create/rename field (used by specs).
    def inline_field_text=(text : String) : Nil
      @inline_field.try(&.buffer.replace_all(text))
    end

    def commit_inline : Bool
      action = @inline_action
      target = @inline_target
      field = @inline_field
      return false if action.none? || target.nil? || field.nil?
      raw = field.buffer.text.strip
      cancel_inline
      return false if raw.empty?
      case action
      when .new_file?   then create_file(target, raw)
      when .new_folder? then create_folder(target, raw)
      when .rename?     then rename_entry(target, raw)
      else                   false
      end
    end

    def duplicate_file(path : String) : String?
      norm = File.expand_path(path)
      return nil unless File.file?(norm)
      dest = unique_copy_path(norm)
      File.copy(norm, dest)
      rebuild
      if FileKind.classify(dest).text? || (@allow_images && FileKind.classify(dest).image?)
        @active_path = dest
        rebuild
        @on_open_file.try &.call(dest)
      end
      dest
    rescue error : File::Error
      report_fs_error("Duplicate failed: #{error.message}")
      nil
    end

    def delete_entry(path : String) : Bool
      norm = File.expand_path(path)
      return false if norm == @root_dir || !File.exists?(norm)
      if File.directory?(norm)
        FileUtils.rm_rf(norm)
        @expanded.reject! { |dir| dir == norm || dir.starts_with?("#{norm}#{File::SEPARATOR}") }
      else
        File.delete(norm)
      end
      if (active = @active_path) && (active == norm || active.starts_with?("#{norm}#{File::SEPARATOR}"))
        @active_path = nil
      end
      @on_delete_path.try &.call(norm)
      rebuild
      true
    rescue error : File::Error
      report_fs_error("Delete failed: #{error.message}")
      false
    end

    protected def wire_tree_background_menu : Nil
      @list << U::Interactive.new unless @list[U::Interactive]?
      @list[U::Interactive].state.on(:context_menu) do |event|
        event.prevent_default
        event.defer { open_root_context_menu(@list); nil }
      end
    end

    protected def wire_row_context_menu(anchor : Entity, row : TreeRow, selectable : Bool) : Nil
      anchor[U::Interactive].state.on(:context_menu) do |event|
        event.prevent_default
        event.stop_propagation
        event.defer { open_row_context_menu(anchor, row, selectable); nil }
      end
    end

    protected def inline_create_row(parent_dir : String, depth : Int32) : Entity?
      return nil unless @inline_action.new_file? || @inline_action.new_folder?
      return nil unless @inline_target == parent_dir
      field = @inline_field || return nil
      icon_spec = @inline_action.new_folder? ? FileIcons.folder(false) : FileIcons.for_path("new.cr")
      build_inline_editor_row(depth, icon_spec, field,
        @inline_action.new_folder? ? "New folder name" : "New file name",
        @inline_action.new_folder? ? "file-nav-new-folder-input" : "file-nav-new-file-input")
    end

    protected def inline_rename_row?(row : TreeRow) : Entity?
      return nil unless @inline_action.rename? && @inline_target == row.path
      field = @inline_field || return nil
      icon_spec = row.directory ? FileIcons.folder(@expanded.includes?(row.path)) : FileIcons.for_path(row.path)
      build_inline_editor_row(row.depth, icon_spec, field, "Rename #{row.name}", "file-nav-rename-input")
    end

    private def build_inline_editor_row(depth : Int32, icon_spec : FileIcons::IconSpec,
                                        field : U::TextField, label : String, test_id : String) : Entity
      row = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, height: L::Length.points(26_f32),
          padding: 3_f32, gap: 6_f32, align: :center, shrink: 0_f32),
        clip: true, rounded_clip: false))
      indent = depth * 14_f32
      if indent > 0_f32
        row << U::Widgets.panel(U::Style.new(
          layout: L::Style.new(width: L::Length.points(indent), height: L::Length.points(1_f32), shrink: 0_f32)))
      end
      icon = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(width: L::Length.points(14_f32), height: L::Length.points(14_f32), shrink: 0_f32)))
      icon << U::Icon.new(icon_spec.path, icon_spec.color)
      row << icon

      input = U::Widgets.text_field(field, U::Style.new(
        layout: L::Style.new(grow: 1_f32, min_width: 0_f32, basis: 0_f32,
          height: L::Length.points(22_f32), padding: 3_f32),
        clip: true, rounded_clip: false))
      input << U::BoxStyle.new(fill: @theme.gutter_background, radius: 3_f32, border: U::Border.new(1_f32, @theme.caret))
      input << U::Semantics.new(:text_field, label, test_id: test_id)
      input << U::RequestFocus.new
      wire_inline_field(input)
      row << input
      row
    end

    private def wire_inline_field(input : Entity) : Nil
      state = input[U::Interactive].state
      state.on(:click) do |event|
        next if event.local_position
        event.defer { commit_inline; nil }
      end
      state.on(:blur) do |event|
        event.defer { cancel_inline; nil }
      end
    end

    private def open_root_context_menu(anchor : Entity) : Nil
      actions = [
        menu_action("New File…") { begin_new_file(@root_dir) },
        menu_action("New Folder…") { begin_new_folder(@root_dir) },
        menu_action("Reveal in Finder") { reveal_in_os(@root_dir, true) },
      ]
      show_context_menu(anchor, actions)
    end

    private def open_row_context_menu(anchor : Entity, row : TreeRow, selectable : Bool) : Nil
      actions = row.directory ? folder_context_actions(row) : file_context_actions(row, selectable)
      show_context_menu(anchor, actions)
    end

    private def folder_context_actions(row : TreeRow) : Array(U::MenuAction)
      path = row.path
      open = @expanded.includes?(path)
      [
        menu_action("New File…") { begin_new_file(path) },
        menu_action("New Folder…") { begin_new_folder(path) },
        menu_action(open ? "Collapse" : "Expand") { toggle_directory(path) },
        menu_action("Rename…") { begin_rename(path) },
        menu_action("Copy Relative Path") { copy_relative_path(path) },
        menu_action("Reveal in Finder") { reveal_in_os(path, true) },
        menu_action("Delete Folder…", danger: true) { show_delete_confirmation(path, true) },
      ]
    end

    private def file_context_actions(row : TreeRow, selectable : Bool) : Array(U::MenuAction)
      path = row.path
      dir = File.dirname(path)
      actions = [] of U::MenuAction
      if selectable
        actions << menu_action("Open") do
          @active_path = path
          rebuild
          @on_open_file.try &.call(path)
        end
      end
      actions << menu_action("New File…") { begin_new_file(dir) }
      actions << menu_action("New Folder…") { begin_new_folder(dir) }
      actions << menu_action("Rename…") { begin_rename(path) }
      actions << menu_action("Duplicate") { duplicate_file(path) }
      actions << menu_action("Copy Relative Path") { copy_relative_path(path) }
      actions << menu_action("Reveal in Finder") { reveal_in_os(path, false) }
      actions << menu_action("Delete…", danger: true) { show_delete_confirmation(path, false) }
      actions
    end

    private def menu_action(title : String, *, danger : Bool = false, &block : ->) : U::MenuAction
      color = danger ? SyntaxTheme.hex(0xF5A18E_u32) : @theme.foreground
      U::MenuAction.new(U::Label.new(title, @font, 12_f32, color), -> do
        close_context_menu
        block.call
        nil
      end)
    end

    private def show_context_menu(anchor : Entity, actions : Array(U::MenuAction)) : Nil
      close_context_menu
      host = @overlay_root || @entity
      menu = U::Widgets.menu(host, anchor, actions, width: 176_f32)
      menu << U::Shown.new(true)
      @context_menu = menu
    end

    private def create_file(dir : String, name : String) : Bool
      return report_invalid_name(name) unless valid_entry_name?(name)
      dest = File.join(dir, name)
      if File.exists?(dest)
        report_fs_error("Already exists: #{name}")
        return false
      end
      Dir.mkdir_p(File.dirname(dest))
      File.write(dest, "")
      @active_path = dest
      rebuild
      @on_open_file.try &.call(dest)
      true
    rescue error : File::Error
      report_fs_error("Create file failed: #{error.message}")
      false
    end

    private def create_folder(dir : String, name : String) : Bool
      return report_invalid_name(name) unless valid_entry_name?(name)
      dest = File.join(dir, name)
      if File.exists?(dest)
        report_fs_error("Already exists: #{name}")
        return false
      end
      Dir.mkdir_p(dest)
      @expanded.add(dest)
      rebuild
      true
    rescue error : File::Error
      report_fs_error("Create folder failed: #{error.message}")
      false
    end

    private def rename_entry(old_path : String, new_name : String) : Bool
      return report_invalid_name(new_name) unless valid_entry_name?(new_name)
      dest = File.join(File.dirname(old_path), new_name)
      return true if dest == old_path
      if File.exists?(dest)
        report_fs_error("Already exists: #{new_name}")
        return false
      end
      File.rename(old_path, dest)
      remap_paths_after_rename(old_path, dest)
      @on_rename_path.try &.call(old_path, dest)
      rebuild
      true
    rescue error : File::Error
      report_fs_error("Rename failed: #{error.message}")
      false
    end

    private def remap_paths_after_rename(old_path : String, new_path : String) : Nil
      prefix = "#{old_path}#{File::SEPARATOR}"
      remapped = Set(String).new
      @expanded.each do |dir|
        if dir == old_path
          remapped.add(new_path)
        elsif dir.starts_with?(prefix)
          remapped.add(new_path + dir[old_path.size..])
        else
          remapped.add(dir)
        end
      end
      @expanded = remapped
      if active = @active_path
        if active == old_path
          @active_path = new_path
        elsif active.starts_with?(prefix)
          @active_path = new_path + active[old_path.size..]
        end
      end
    end

    private def valid_entry_name?(name : String) : Bool
      !name.empty? && !name.includes?('/') && !name.includes?('\\') && name != "." && name != ".."
    end

    private def report_invalid_name(name : String) : Bool
      report_fs_error("Invalid name: #{name}")
      false
    end

    private def unique_copy_path(path : String) : String
      dir = File.dirname(path)
      ext = File.extname(path)
      stem = File.basename(path, ext)
      candidate = File.join(dir, "#{stem}_copy#{ext}")
      return candidate unless File.exists?(candidate)
      counter = 2
      loop do
        candidate = File.join(dir, "#{stem}_copy_#{counter}#{ext}")
        return candidate unless File.exists?(candidate)
        counter += 1
      end
    end

    private def copy_relative_path(path : String) : Nil
      rel = relative_path(path)
      if cb = @on_copy_path
        cb.call(rel)
        return
      end
      {% if flag?(:darwin) %}
        Process.run("pbcopy", input: IO::Memory.new(rel)) rescue nil
      {% end %}
    end

    private def reveal_in_os(path : String, is_dir : Bool) : Nil
      {% if flag?(:darwin) %}
        args = is_dir ? [path] : ["-R", path]
        Process.new("open", args)
      {% elsif flag?(:win32) %}
        Process.new("explorer", is_dir ? [path] : ["/select,#{path}"])
      {% else %}
        Process.new("xdg-open", [is_dir ? path : File.dirname(path)])
      {% end %}
    rescue
    end

    private def show_delete_confirmation(path : String, is_dir : Bool) : Nil
      body = ensure_delete_dialog
      body.children.to_a.each &.kill!

      kind = is_dir ? "folder" : "file"
      name = File.basename(path)
      body << U::Widgets.label(U::Label.new("Delete #{kind}?", @font, 15_f32, Garnet::Color::WHITE),
        U::Style.new(layout: L::Style.new(shrink: 0_f32), clip: true, rounded_clip: false))
      body << U::Widgets.label(U::Label.new("Permanently delete \"#{name}\"? This cannot be undone.", @font, 12.5_f32, @theme.gutter_active_foreground),
        U::Style.new(layout: L::Style.new(grow: 1_f32, min_height: 0_f32), clip: true, rounded_clip: false))

      actions = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, gap: 8_f32, align: :center, justify: :end, shrink: 0_f32),
        clip: false, rounded_clip: false))
      actions << delete_dialog_button("Cancel", @theme.active_line, @theme.foreground, "file-nav-delete-cancel") do
        dismiss_delete_dialog
      end
      actions << delete_dialog_button("Delete", SyntaxTheme.hex(0x5A252C_u32), SyntaxTheme.hex(0xF5B5BC_u32), "file-nav-delete-confirm") do
        dismiss_delete_dialog
        delete_entry(path)
      end
      body << actions
      @delete_dialog.try { |dlg| dlg << U::Shown.new(true) }
    end

    private def ensure_delete_dialog : Entity
      if (existing = @delete_body) && !existing.dead? && (dlg = @delete_dialog) && !dlg.dead?
        return existing
      end
      host = @overlay_root || @entity
      dialog = U::Widgets.dialog(host, 400_f32, 148_f32,
        label: "Delete file", alert: true, dismiss_outside: true,
        backdrop: Garnet::Color.new(0_f32, 0_f32, 0_f32, 0.50_f32))
      dialog << U::BoxStyle.new(fill: @theme.popup_background, radius: 8_f32,
        border: U::Border.new(1_f32, @theme.popup_border))
      body = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :column, grow: 1_f32, padding: 16_f32, gap: 10_f32),
        clip: true, rounded_clip: false))
      dialog << body
      @delete_dialog = dialog
      @delete_body = body
      body
    end

    private def dismiss_delete_dialog : Nil
      @delete_dialog.try { |dlg| dlg << U::Shown.new(false) unless dlg.dead? }
    end

    private def delete_dialog_button(text : String, fill : Garnet::Color, fg : Garnet::Color,
                                     test_id : String, &action : ->) : Entity
      btn = U::Widgets.button(U::Label.new(text, @font, 12.5_f32, fg),
        U::Style.new(layout: L::Style.new(height: L::Length.points(28_f32), padding: 7_f32,
          align: :center, justify: :center, shrink: 0_f32), clip: true, rounded_clip: false))
      btn << U::BoxStyle.new(fill: fill, radius: 4_f32)
      btn << U::CursorHint.new(:hand)
      btn << U::Semantics.new(:button, text, test_id: test_id)
      btn[U::Interactive].state.on(:click) do |event|
        event.defer { action.call; nil }
      end
      btn
    end

    private def report_fs_error(message : String) : Nil
      @on_error.try &.call(message)
    end
  end
end
