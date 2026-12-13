module Garnet::CodeEditor
  # A Garnet UI panel for a `DAP::Session`: Continue, Pause, Step Over,
  # Step In, Step Out and Detach buttons, the stopped thread's call stack
  # (click a frame to select it) and an expandable variables tree.
  #
  # The panel is pull-based. Call `#refresh` once per frame (after
  # `CodePane#poll`, which polls the session); it rebuilds only when the
  # session's `revision` or the panel's own expansion state changed.
  #
  # ```
  # panel = DebugPanel.new(ui_font)
  # dock << panel.entity
  # panel.session = pane.attach_debugger(game_pid)
  # # each frame:
  # pane.poll
  # panel.refresh
  # ```
  class DebugPanel
    alias U = Garnet::UI
    alias L = Garnet::Layout

    # Variable rows drawn at most, guarding against huge containers.
    ROW_LIMIT = 400
    # Deepest variable nesting drawn.
    DEPTH_LIMIT = 10

    getter entity : Entity
    getter session : DAP::Session? = nil
    # Expanded tree nodes, keyed by their name path (`Locals/hero/position`),
    # so expansion survives steps.
    getter expanded = Set(String).new

    @toolbar : Entity
    @status : Entity
    @body : Entity
    @seen : Tuple(UInt64, UInt64, UInt64)? = nil
    @layout_revision = 0_u64
    @rows = 0

    def initialize(@font : Garnet::Text::FontFamily, @theme : SyntaxTheme = SyntaxTheme.zed_one_dark)
      @entity = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :column, grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32),
        clip: true, rounded_clip: false))
      @entity << U::BoxStyle.new(fill: @theme.background)
      @entity << U::Semantics.new(:navigation, "Debugger", test_id: "debug-panel")
      @toolbar = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, height: L::Length.points(34_f32), padding: 4_f32, gap: 4_f32,
          align: :center, shrink: 0_f32),
        clip: true, rounded_clip: false))
      @toolbar << U::BoxStyle.new(fill: @theme.gutter_background, bottom: U::Border.new(1_f32, @theme.gutter_border))
      @toolbar << U::Semantics.new(:toolbar, "Debugger controls")
      @status = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, grow: 1_f32, min_width: 0_f32, basis: 0_f32, align: :center),
        clip: true, rounded_clip: false))
      @body = U::Widgets.scroll_view(L::Style.new(direction: :column, grow: 1_f32, min_height: 0_f32, basis: 0_f32,
        padding: 6_f32, gap: 1_f32))
      @entity << @toolbar
      @entity << @body
      build_toolbar
      refresh
    end

    # Shows *session* (or nothing).
    def session=(session : DAP::Session?) : DAP::Session?
      @session = session
      @seen = nil
      session
    end

    # Rebuilds the panel when the session or expansion state changed.
    def refresh : Nil
      session = @session
      key = {session.try(&.object_id) || 0_u64, session.try(&.revision) || 0_u64, @layout_revision}
      return if key == @seen
      @seen = key
      rebuild_status
      rebuild_body
    end

    # Toggles the tree node at name path *path*.
    def toggle(path : String) : Nil
      @expanded.add?(path) || @expanded.delete(path)
      @layout_revision += 1
    end

    # The status line text (for hosts and specs).
    def status_text : String
      session = @session
      return "Not debugging" unless session
      case session.state
      in .initializing?  then "Starting debugger…"
      in .configuring?   then "Attaching…"
      in .running?       then "Running"
      in .stopped?       then "Paused#{session.stop_reason.try { |reason| " (#{reason})" }}"
      in .disconnecting? then "Disconnecting…"
      in .ended?         then ended_text(session)
      end
    end

    private def ended_text(session : DAP::Session) : String
      if failure = session.failure
        "Ended: #{failure}"
      elsif code = session.exit_code
        "Exited with code #{code}"
      else
        "Detached"
      end
    end

    private def build_toolbar : Nil
      @toolbar << tool_button("Continue", "debug:continue") { @session.try(&.resume) }
      @toolbar << tool_button("Pause", "debug:pause") { @session.try(&.pause) }
      @toolbar << tool_button("Step Over", "debug:step-over") { @session.try(&.step_over) }
      @toolbar << tool_button("Step In", "debug:step-in") { @session.try(&.step_in) }
      @toolbar << tool_button("Step Out", "debug:step-out") { @session.try(&.step_out) }
      @toolbar << tool_button("Detach", "debug:detach") { @session.try(&.disconnect) }
      @toolbar << @status
    end

    private def rebuild_status : Nil
      @status.children.to_a.each &.kill!
      @status << U::Widgets.label(U::Label.new(status_text, @font, 11.5_f32, @theme.gutter_active_foreground),
        U::Style.new(layout: L::Style.new(padding: 4_f32), clip: true, rounded_clip: false))
    end

    private def rebuild_body : Nil
      @body.children.to_a.each &.kill!
      @rows = 0
      session = @session
      return unless session && session.stopped?
      @body << heading("Call Stack")
      session.frames.each_with_index do |frame, index|
        @body << frame_row(session, frame, index)
      end
      @body << heading("Variables")
      session.scopes.each do |scope|
        path = scope.name
        open = scope_open?(session, scope)
        @body << tree_row(path, "#{open ? "▾" : "▸"} #{scope.name}", 0, "debug-scope:#{path}", @theme.color_for("type"))
        add_variables(session, scope.variables_reference, path, 1) if open
      end
    end

    # The first cheap scope starts expanded until the user collapses it.
    private def scope_open?(session : DAP::Session, scope : DAP::Scope) : Bool
      default_open = session.scopes.find { |item| !item.expensive }.try(&.name) == scope.name
      default_open ? !@expanded.includes?("!#{scope.name}") : @expanded.includes?(scope.name)
    end

    private def add_variables(session : DAP::Session, reference : Int64, parent : String, depth : Int32) : Nil
      return if depth > DEPTH_LIMIT
      list = session.variables(reference)
      unless list
        @body << tree_row(nil, "Loading…", depth, nil, @theme.gutter_foreground)
        return
      end
      list.each do |var|
        return if @rows >= ROW_LIMIT
        path = "#{parent}/#{var.name}"
        open = var.expandable? && @expanded.includes?(path)
        marker = var.expandable? ? (open ? "▾ " : "▸ ") : "  "
        type = var.type.try { |name| " : #{name}" } || ""
        text = "#{marker}#{var.name}#{type} = #{var.value}"
        @body << tree_row(var.expandable? ? path : nil, text, depth, "debug-var:#{path}", @theme.foreground)
        add_variables(session, var.variables_reference, path, depth + 1) if open
      end
    end

    private def frame_row(session : DAP::Session, frame : DAP::StackFrame, index : Int32) : Entity
      location = frame.path.try { |path| "  #{File.basename(path)}:#{frame.line}" } || ""
      selected = index == session.selected_frame
      color = selected ? Garnet::Color::WHITE : @theme.gutter_active_foreground
      row = U::Widgets.button(U::Label.new("#{frame.name}#{location}", @font, 12_f32, color), row_style)
      row << U::BoxStyle.new(fill: selected ? @theme.popup_selected : nil, radius: 3_f32)
      row << U::CursorHint.new(:hand)
      row << U::Semantics.new(:button, frame.name, test_id: "debug-frame:#{index}")
      row[U::Interactive].state.on(:click) do |event|
        event.defer { session.select_frame(index); nil }
      end
      row
    end

    private def tree_row(toggle_path : String?, text : String, depth : Int32, test_id : String?,
                         color : Garnet::Color) : Entity
      @rows += 1
      line = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :row, shrink: 0_f32, align: :center),
        clip: true, rounded_clip: false))
      line << U::Widgets.panel(U::Style.new(layout: L::Style.new(width: L::Length.points(depth * 14_f32), shrink: 0_f32)))
      label = U::Label.new(text, @font, 12_f32, color)
      unless toggle_path
        item = U::Widgets.label(label, row_style)
        item << U::Semantics.new(:tree_item, text, test_id: test_id) if test_id
        line << item
        return line
      end
      item = U::Widgets.button(label, row_style)
      item << U::CursorHint.new(:hand)
      item << U::Semantics.new(:tree_item, text, test_id: test_id)
      key = depth == 0 && default_scope?(toggle_path) ? "!#{toggle_path}" : toggle_path
      item[U::Interactive].state.on(:click) do |event|
        event.defer { toggle(key); nil }
      end
      line << item
      line
    end

    private def default_scope?(name : String) : Bool
      @session.try(&.scopes.find { |item| !item.expensive }.try(&.name)) == name
    end

    private def row_style : U::Style
      U::Style.new(layout: L::Style.new(direction: :row, height: L::Length.points(20_f32), shrink: 0_f32,
        padding: 2_f32, align: :center), clip: true, rounded_clip: false)
    end

    private def heading(text : String) : Entity
      U::Widgets.label(U::Label.new(text.upcase, @font, 10.5_f32, @theme.gutter_foreground),
        U::Style.new(layout: L::Style.new(height: L::Length.points(22_f32), shrink: 0_f32,
          padding: 4_f32), clip: true, rounded_clip: false))
    end

    private def tool_button(text : String, test_id : String, &action : -> Nil) : Entity
      btn = U::Widgets.button(U::Label.new(text, @font, 12_f32, @theme.foreground),
        U::Style.new(layout: L::Style.new(height: L::Length.points(26_f32), padding: 6_f32,
          align: :center, justify: :center, shrink: 0_f32), clip: true, rounded_clip: false))
      btn << U::BoxStyle.new(fill: @theme.active_line, radius: 4_f32, border: U::Border.new(1_f32, @theme.popup_border))
      btn << U::CursorHint.new(:hand)
      btn << U::Semantics.new(:button, text, test_id: test_id)
      btn[U::Interactive].state.on(:click) do |event|
        event.defer do
          action.call
          @layout_revision += 1
          nil
        end
      end
      btn
    end
  end
end
