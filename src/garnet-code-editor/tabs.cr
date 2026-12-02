module Garnet::CodeEditor
  # Multi-file code & asset-preview pane with sub-tabs at the top, a
  # `CodeEditorView` for textual files, and an `ImagePreviewView` for images.
  class CodePane
    alias U = Garnet::UI
    alias L = Garnet::Layout
    alias TabItem = CodeBuffer | ImageTab

    private SIDEBAR_LEFT_CLOSED = Garnet::Vector::Path.build do |path|
      path.move_to(0, 0); path.line_to(14, 0); path.line_to(14, 12); path.line_to(0, 12); path.close
      path.move_to(2, 2); path.line_to(2, 10); path.line_to(4, 10); path.line_to(4, 2); path.close
      path.move_to(6, 2); path.line_to(6, 10); path.line_to(12, 10); path.line_to(12, 2); path.close
    end

    getter entity : Entity
    getter editor : CodeEditorView
    getter image_preview : ImagePreviewView
    getter tabs = [] of TabItem
    getter active_index : Int32? = nil
    # Breakpoints toggled in the gutter, per file; a debug session sends them.
    getter breakpoints = BreakpointStore.new

    property image_loader : Proc(String, Garnet::Graphics::Texture?)? = nil
    property on_active_change : Proc(String?, Nil)?
    property on_save : Proc(CodeBuffer, Nil)?

    @tab_bar : Entity
    @tabs_strip : Entity
    @ui_font : Garnet::Text::FontFamily
    @theme : SyntaxTheme
    @registry : TreeSitter::LanguageRegistry
    @sidebar_collapsed : Garnet::Signals::State(Bool)?
    @overlay_root : Entity? = nil
    @confirm_shown = Garnet::Signals::State(Bool).new(false)
    @confirm_dialog : Entity? = nil
    @confirm_body : Entity? = nil
    @pending_close_index : Int32? = nil
    @pending_quit_callback : Proc(Nil)? = nil

    def initialize(code_font : Garnet::Text::FontFamily, @ui_font : Garnet::Text::FontFamily = code_font,
                   workspace_root : String? = nil,
                   @theme : SyntaxTheme = SyntaxTheme.zed_one_dark,
                   @registry : TreeSitter::LanguageRegistry = TreeSitter::LanguageRegistry.default,
                   @image_loader : Proc(String, Garnet::Graphics::Texture?)? = nil,
                   @sidebar_collapsed : Garnet::Signals::State(Bool)? = nil)
      @entity = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :column, grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32),
        clip: true, rounded_clip: false))

      @tab_bar = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, height: L::Length.points(36_f32),
          padding: 3_f32, gap: 4_f32, align: :center, shrink: 0_f32),
        clip: true, rounded_clip: false))
      @tab_bar << U::BoxStyle.new(fill: @theme.gutter_background, bottom: U::Border.new(1_f32, @theme.gutter_border))

      if collapsed_state = @sidebar_collapsed
        expand_btn = U::Widgets.button(style: U::Style.new(
          layout: L::Style.new(width: L::Length.points(26_f32), height: L::Length.points(26_f32),
            padding: 6_f32, shrink: 0_f32, display: collapsed_state.get),
          clip: true, rounded_clip: false))
        expand_btn << U::Icon.new(SIDEBAR_LEFT_CLOSED, @theme.gutter_active_foreground)
        expand_btn << U::Semantics.new(:button, "Expand Files", test_id: "toggle:files")
        expand_btn << U::CursorHint.new(:hand)
        estate = expand_btn[U::Interactive].state
        escope = U::Scope.new
        expand_btn << U::Retained.new(escope)
        escope.bind(collapsed_state) do |closed|
          expand_btn << expand_btn[U::Style].with_display(closed) unless expand_btn.dead?
        end
        eappearance = Garnet::Signals::Computed(Tuple(Bool, Bool)).new { {estate.hovered.get, estate.pressed.get} }
        escope.bind(eappearance) do |(hovered, pressed)|
          fill = pressed ? @theme.popup_selected : (hovered ? @theme.active_line : nil)
          expand_btn << U::BoxStyle.new(fill: fill, radius: 4_f32) unless expand_btn.dead?
        end
        estate.on(:click) do |event|
          event.defer { collapsed_state.set(false); nil }
        end
        @tab_bar << expand_btn
      end

      @tabs_strip = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, grow: 1_f32, min_width: 0_f32, basis: 0_f32,
          gap: 3_f32, align: :center),
        clip: true, rounded_clip: false))
      @tab_bar << @tabs_strip

      autocomplete = AutocompleteEngine.new(workspace_root)
      @editor = CodeEditorView.new(code_font, @ui_font, theme: @theme, autocomplete: autocomplete)
      @image_preview = ImagePreviewView.new(@ui_font, theme: @theme)
      @image_preview.entity << @image_preview.entity[U::Style].with_display(false)

      @editor.breakpoints = @breakpoints
      @editor.on_save = ->(buf : CodeBuffer) do
        record_save(buf)
        rebuild_tabs
        @on_save.try &.call(buf)
        nil
      end
      @editor.on_buffer_change = ->(_buf : CodeBuffer) do
        rebuild_tabs
        nil
      end

      @entity << @tab_bar
      @entity << @editor.entity
      @entity << @image_preview.entity
      rebuild_tabs
    end

    def workspace_root=(root : String?) : Nil
      @editor.autocomplete.workspace_root = root
    end

    # Mounts modal confirmation dialogs on the top-level UI stage so their
    # backdrop covers the full window.
    def attach_overlay_root(root : Entity) : Nil
      @overlay_root = root
    end

    def dirty_buffers : Array(CodeBuffer)
      buffers.select(&.dirty?)
    end

    def dirty? : Bool
      @tabs.any? { |t| t.is_a?(CodeBuffer) && t.dirty? }
    end

    def confirm_open? : Bool
      @confirm_shown.get
    end

    # Requests closing tab *index*, prompting to save if it has unsaved edits.
    def request_close_tab(index : Int32) : Nil
      return unless 0 <= index < @tabs.size
      tab = @tabs[index]
      if tab.is_a?(CodeBuffer) && tab.dirty?
        @pending_close_index = index
        @pending_quit_callback = nil
        show_confirm_dialog(
          "Save changes to #{tab.display_name}?",
          "Your changes will be discarded if you close without saving.",
          save_label: "Save & Close",
          discard_label: "Discard"
        )
      else
        close_tab(index)
      end
    end

    # Checks for any unsaved code tabs before closing the workspace/window.
    # Invokes *on_proceed* immediately when clean, or after Save/Discard.
    def request_close_all(&on_proceed : -> Nil) : Bool
      dirty = dirty_buffers
      if dirty.empty?
        on_proceed.call
        return true
      end
      @pending_close_index = nil
      @pending_quit_callback = on_proceed
      title = if dirty.size == 1
                "Save changes to #{dirty.first.display_name}?"
              else
                "Save changes to #{dirty.size} unsaved files?"
              end
      show_confirm_dialog(
        title,
        "Unsaved code changes will be discarded if you close without saving.",
        save_label: "Save & Quit",
        discard_label: "Discard & Quit"
      )
      false
    end

    def dismiss_confirm : Nil
      @pending_close_index = nil
      @pending_quit_callback = nil
      @confirm_shown.set(false)
    end

    def buffers : Array(CodeBuffer)
      @tabs.compact_map { |t| t.as?(CodeBuffer) }
    end

    def active_tab : TabItem?
      @active_index.try { |i| @tabs[i]? }
    end

    def active_buffer : CodeBuffer?
      active_tab.as?(CodeBuffer)
    end

    def active_image : ImageTab?
      active_tab.as?(ImageTab)
    end

    def active_path : String?
      active_tab.try(&.path)
    end

    def open_paths : Array(String)
      @tabs.compact_map(&.path)
    end

    def sync_status : Nil
      if active_tab.is_a?(ImageTab)
        @image_preview.sync_status
      else
        @editor.sync_status
      end
    end

    # Opens a textual file in the code editor or an image file in the image
    # previewer. Returns `nil` for non-textual binary files (or images when no
    # `image_loader` is configured).
    def open_file(path : String) : TabItem?
      normalized = File.expand_path(path)
      if idx = @tabs.index { |t| t.path.try { |p| File.expand_path(p) == normalized } }
        select_tab(idx)
        return @tabs[idx]
      end

      case FileKind.classify(normalized)
      when .binary?
        nil
      when .image?
        loader = @image_loader
        return nil unless loader && File.file?(normalized)
        tex = loader.call(normalized)
        return nil unless tex
        size = File.size(normalized) rescue 0_i64
        open_tab(ImageTab.new(normalized, tex, size))
      when .text?
        buf = CodeBuffer.open(normalized, registry: @registry)
        open_buffer(buf)
      end
    end

    def open_buffer(buffer : CodeBuffer) : CodeBuffer
      open_tab(buffer)
      buffer
    end

    def open_tab(tab : TabItem) : TabItem
      @tabs << tab
      select_tab(@tabs.size - 1)
      tab
    end

    def select_tab(index : Int32) : Nil
      return unless 0 <= index < @tabs.size
      @active_index = index
      apply_active_tab
      rebuild_tabs
      @on_active_change.try &.call(active_path)
    end

    def close_tab(index : Int32) : Nil
      return unless 0 <= index < @tabs.size
      @tabs.delete_at(index)
      if @tabs.empty?
        @active_index = nil
      else
        cur = @active_index || 0
        @active_index = if index < cur
                          cur - 1
                        elsif index == cur
                          {index, @tabs.size - 1}.min
                        else
                          cur
                        end
      end
      apply_active_tab
      rebuild_tabs
      @on_active_change.try &.call(active_path)
    end

    def save_active : Bool
      buf = active_buffer
      return false unless buf
      if buf.save
        record_save(buf)
        rebuild_tabs
        @on_save.try &.call(buf)
        true
      else
        false
      end
    end

    def save_all : Int32
      saved = 0
      @tabs.each do |tab|
        if tab.is_a?(CodeBuffer) && tab.dirty? && tab.save
          saved += 1
          record_save(tab)
          @on_save.try &.call(tab)
        end
      end
      rebuild_tabs if saved > 0
      saved
    end

    private def apply_active_tab : Nil
      case current = active_tab
      when ImageTab
        @editor.buffer = nil
        @image_preview.image = current
        @editor.entity << @editor.entity[U::Style].with_display(false)
        @image_preview.entity << @image_preview.entity[U::Style].with_display(true)
      when CodeBuffer
        @image_preview.image = nil
        @editor.buffer = current
        @image_preview.entity << @image_preview.entity[U::Style].with_display(false)
        @editor.entity << @editor.entity[U::Style].with_display(true)
      else
        @image_preview.image = nil
        @editor.buffer = nil
        @image_preview.entity << @image_preview.entity[U::Style].with_display(false)
        @editor.entity << @editor.entity[U::Style].with_display(true)
      end
    end

    private def rebuild_tabs : Nil
      @tabs_strip.children.to_a.each &.kill!
      if @tabs.empty?
        hint = U::Widgets.label(U::Label.new("No open files", @ui_font, 12_f32, @theme.gutter_foreground),
          U::Style.new(layout: L::Style.new(padding: 4_f32), clip: true, rounded_clip: false))
        @tabs_strip << hint
        return
      end

      @tabs.each_with_index do |item, idx|
        active = idx == @active_index
        tab_bg = active ? @theme.background : @theme.gutter_background
        tab_fg = active ? Garnet::Color::WHITE : @theme.gutter_active_foreground

        tab = U::Widgets.panel(U::Style.new(
          layout: L::Style.new(direction: :row, height: L::Length.points(28_f32),
            padding: 4_f32, gap: 6_f32, align: :center, shrink: 0_f32),
          clip: true, rounded_clip: false))
        tab << U::BoxStyle.new(
          fill: tab_bg,
          radius: 3_f32,
          bottom: active ? U::Border.new(2_f32, @theme.caret) : nil,
          border: active ? nil : U::Border.new(1_f32, @theme.gutter_border)
        )

        dirty = item.is_a?(CodeBuffer) && item.dirty?
        # Blue unsaved-changes dot shown ONLY when the tab has unsaved edits
        if dirty
          dot = U::Widgets.panel(U::Style.new(
            layout: L::Style.new(width: L::Length.points(7_f32), height: L::Length.points(7_f32), shrink: 0_f32),
            clip: false, rounded_clip: false))
          dot << U::BoxStyle.new(fill: @theme.caret, radius: 3.5_f32)
          dot << U::Semantics.new(:status, "Unsaved changes", test_id: "code-tab-dirty:#{idx}")
          tab << dot
        end

        title = item.display_name
        select_btn = U::Widgets.button(U::Label.new(title, @ui_font, 12_f32, tab_fg),
          U::Style.new(layout: L::Style.new(padding: 2_f32, shrink: 0_f32), clip: true, rounded_clip: false))
        select_btn << U::CursorHint.new(:hand)
        select_btn << U::Semantics.new(:tab, title, test_id: "code-tab:#{idx}")
        select_btn[U::Interactive].state.on(:click) do |event|
          event.defer { select_tab(idx); nil }
        end
        tab << select_btn

        close_btn = U::Widgets.button(U::Label.new("×", @ui_font, 13_f32, @theme.gutter_foreground),
          U::Style.new(layout: L::Style.new(width: L::Length.points(18_f32), height: L::Length.points(18_f32),
            align: :center, justify: :center, shrink: 0_f32), clip: true, rounded_clip: false))
        close_btn << U::CursorHint.new(:hand)
        close_btn << U::Semantics.new(:button, "Close #{item.display_name}", test_id: "code-tab-close:#{idx}")
        close_btn[U::Interactive].state.on(:click) do |event|
          event.defer { request_close_tab(idx); nil }
        end
        tab << close_btn

        @tabs_strip << tab
      end
    end

    private def ensure_confirm_dialog : Entity
      if (existing = @confirm_body) && !existing.dead? && (dlg = @confirm_dialog) && !dlg.dead?
        return existing
      end
      host = @overlay_root || @entity
      dialog = U::Widgets.dialog(host, @confirm_shown, 420_f32, 156_f32,
        label: "Unsaved changes", alert: true, dismiss_outside: true,
        backdrop: Garnet::Color.new(0_f32, 0_f32, 0_f32, 0.50_f32))
      dialog << U::BoxStyle.new(fill: @theme.popup_background, radius: 8_f32,
        border: U::Border.new(1_f32, @theme.popup_border))
      body = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :column, grow: 1_f32, padding: 16_f32, gap: 10_f32),
        clip: true, rounded_clip: false))
      dialog << body
      @confirm_dialog = dialog
      @confirm_body = body
      body
    end

    private def show_confirm_dialog(title : String, message : String, *, save_label : String, discard_label : String) : Nil
      body = ensure_confirm_dialog
      body.children.to_a.each &.kill!

      body << U::Widgets.label(U::Label.new(title, @ui_font, 15_f32, Garnet::Color::WHITE),
        U::Style.new(layout: L::Style.new(shrink: 0_f32), clip: true, rounded_clip: false))
      body << U::Widgets.label(U::Label.new(message, @ui_font, 12.5_f32, @theme.gutter_active_foreground),
        U::Style.new(layout: L::Style.new(grow: 1_f32, min_height: 0_f32), clip: true, rounded_clip: false))

      actions = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, gap: 8_f32, align: :center, justify: :end, shrink: 0_f32),
        clip: false, rounded_clip: false))

      cancel_btn = dialog_button("Cancel", @theme.active_line, @theme.foreground, "unsaved-cancel") do
        dismiss_confirm
      end
      discard_btn = dialog_button(discard_label, SyntaxTheme.hex(0x5A252C_u32), SyntaxTheme.hex(0xF5B5BC_u32), "unsaved-discard") do
        idx = @pending_close_index
        quit = @pending_quit_callback
        dismiss_confirm
        if idx
          close_tab(idx)
        elsif quit
          quit.call
        end
      end
      save_btn = dialog_button(save_label, @theme.caret, SyntaxTheme.hex(0x0E141F_u32), "unsaved-save") do
        idx = @pending_close_index
        quit = @pending_quit_callback
        dismiss_confirm
        if idx
          if (tab = @tabs[idx]?) && tab.is_a?(CodeBuffer)
            if tab.save
              record_save(tab)
              @on_save.try &.call(tab)
            end
          end
          close_tab(idx)
        elsif quit
          save_all
          quit.call
        end
      end

      actions << cancel_btn
      actions << discard_btn
      actions << save_btn
      body << actions
      @confirm_shown.set(true)
    end

    private def dialog_button(text : String, fill : Garnet::Color, fg : Garnet::Color, test_id : String, &action : -> Nil) : Entity
      btn = U::Widgets.button(U::Label.new(text, @ui_font, 12.5_f32, fg),
        U::Style.new(layout: L::Style.new(height: L::Length.points(30_f32), padding: 7_f32,
          align: :center, justify: :center, shrink: 0_f32), clip: true, rounded_clip: false))
      btn << U::BoxStyle.new(fill: fill, radius: 5_f32, border: U::Border.new(1_f32, @theme.popup_border))
      btn << U::CursorHint.new(:hand)
      btn << U::Semantics.new(:button, text, test_id: test_id)
      btn[U::Interactive].state.on(:click) do |event|
        event.defer { action.call; nil }
      end
      btn
    end

    private def file_accent_color(name : String) : Garnet::Color
      base = name.downcase
      return @theme.color_for("string") if base == "build" || base.starts_with?("build-")
      case File.extname(base)
      when ".cr", ".ecr" then @theme.color_for("function")
      when ".glsl", ".vert", ".frag", ".comp", ".geom", ".tesc", ".tese"
        @theme.color_for("property")
      when ".json", ".gltf" then @theme.color_for("type")
      when ".yml", ".yaml", ".toml", ".lock"
        @theme.color_for("operator")
      when ".svg", ".xml", ".plist"
        @theme.color_for("keyword")
      when ".png", ".jpg", ".jpeg", ".bmp", ".tga", ".gif"
        @theme.color_for("constant")
      when ".md", ".markdown", ".sh", ".bash", ".zsh"
        @theme.color_for("string")
      else @theme.gutter_active_foreground
      end
    end
  end
end
