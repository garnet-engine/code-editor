require "garnet-text-harfbuzz"
require "harfbuzz/testing"

module SpecFonts
  def self.family : Garnet::Text::FontFamily
    font = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
    Garnet::Text::FontFamily.new([font.as(Garnet::Text::Font)])
  end
end
