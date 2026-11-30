module Garnet::CodeEditor
  record ImageTab, path : String, texture : Garnet::Graphics::Texture, file_size : Int64 do
    def display_name : String
      File.basename(path)
    end
  end

  # Centered, aspect-preserving image preview pane with alpha checkerboard
  # backdrop and resolution/size status bar.
  class ImagePreviewView
    alias U = Garnet::UI
    alias L = Garnet::Layout
    alias G = Garnet::Graphics

    getter entity : Entity
    getter image : ImageTab? = nil

    @ui_font : Garnet::Text::FontFamily
    @theme : SyntaxTheme
    @surface : Entity
    @status_bar : Entity
    @status_text : String = ""
    @last_zoom_pct : Int32 = 100
    @checker_light : Garnet::Color
    @checker_dark : Garnet::Color

    def initialize(@ui_font : Garnet::Text::FontFamily, @theme : SyntaxTheme = SyntaxTheme.zed_one_dark)
      @checker_light = SyntaxTheme.hex(0x282E3A_u32)
      @checker_dark = SyntaxTheme.hex(0x1E232D_u32)

      @entity = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :column, grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32),
        clip: true, rounded_clip: false))

      @surface = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32),
        clip: true, rounded_clip: false))
      @surface << U::BoxStyle.new(fill: @theme.background)

      @status_bar = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, height: L::Length.points(24_f32),
          padding: 4_f32, gap: 12_f32, align: :center, shrink: 0_f32),
        clip: true, rounded_clip: false))
      @status_bar << U::BoxStyle.new(fill: @theme.status_background, top: U::Border.new(1_f32, @theme.gutter_border))

      @surface << U::ContentPaint.new do |canvas, w, h|
        paint_preview(canvas, w, h)
      end

      @entity << @surface
      @entity << @status_bar
      rebuild_status
    end

    def image=(tab : ImageTab?) : Nil
      return if @image == tab
      @image = tab
      @last_zoom_pct = 100
      rebuild_status
    end

    def sync_status : Nil
      rebuild_status
    end

    private def paint_preview(canvas : G::Recorder, w : Float32, h : Float32) : Nil
      tab = @image
      return unless tab
      tex = tab.texture
      tw = {tex.width, 1}.max.to_f32
      th = {tex.height, 1}.max.to_f32

      pad = 28_f32
      avail_w = {w - pad * 2, 32_f32}.max
      avail_h = {h - pad * 2, 32_f32}.max

      # Fit inside viewport; upscale small pixel-art sprites up to 4x for clarity
      max_scale = (tw <= 128_f32 && th <= 128_f32) ? 4.0_f32 : 1.0_f32
      scale = {avail_w / tw, avail_h / th, max_scale}.min
      dw = (tw * scale).round
      dh = (th * scale).round
      dx = ((w - dw) * 0.5_f32).floor
      dy = ((h - dh) * 0.5_f32).floor
      @last_zoom_pct = (scale * 100_f32).round.to_i

      # Subtle outer frame border
      fill_rect(canvas, dx - 1_f32, dy - 1_f32, dw + 2_f32, dh + 2_f32, @theme.gutter_border)

      # Checkerboard background so alpha transparency is obvious
      tile = 12_f32
      fill_rect(canvas, dx, dy, dw, dh, @checker_dark)
      cols = (dw / tile).ceil.to_i
      rows = (dh / tile).ceil.to_i
      # Cap checkerboard quads for very large images
      if cols * rows <= 1600
        rows.times do |r|
          cols.times do |c|
            next unless ((r + c) & 1) == 0
            cx = dx + c * tile
            cy = dy + r * tile
            cw = {tile, dx + dw - cx}.min
            ch = {tile, dy + dh - cy}.min
            fill_rect(canvas, cx, cy, cw, ch, @checker_light)
          end
        end
      else
        fill_rect(canvas, dx, dy, dw, dh, @checker_light)
      end

      # Draw the image texture
      canvas.save do
        canvas.translate(dx, dy)
        canvas.draw_image(G::TextureRegion.new(tex), dw, dh)
      end
    end

    private def fill_rect(canvas : G::Recorder, x : Float32, y : Float32, w : Float32, h : Float32, color : Garnet::Color) : Nil
      return if w <= 0_f32 || h <= 0_f32
      canvas.save do
        canvas.translate(x, y)
        canvas.scale(w, h)
        canvas.draw_mesh(G::Drawing::QUAD, G::Material.new(G::TextureRegion.new(G::Drawing.white), tint: color))
      end
    end

    private def rebuild_status : Nil
      text = if tab = @image
               ext = File.extname(tab.path).lchop('.').upcase
               ext = "Image" if ext.empty?
               "#{ext} Preview   |   #{tab.texture.width} × #{tab.texture.height} px   |   #{format_bytes(tab.file_size)}   |   #{@last_zoom_pct}%"
             else
               "No preview open"
             end
      return if text == @status_text
      @status_text = text
      @status_bar.children.to_a.each &.kill!
      @status_bar << U::Widgets.label(U::Label.new(text, @ui_font, 11.5_f32, @theme.gutter_active_foreground))
    end

    private def format_bytes(bytes : Int64) : String
      if bytes >= 1024 * 1024
        "#{(bytes / (1024.0 * 1024.0)).round(2)} MB"
      elsif bytes >= 1024
        "#{(bytes / 1024.0).round(1)} KB"
      else
        "#{bytes} B"
      end
    end
  end
end
