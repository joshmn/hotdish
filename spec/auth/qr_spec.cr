require "../spec_helper"
require "../../src/hotdish/auth/**"

describe Hotdish::Auth::QR do
  it "computes Reed-Solomon codewords like the QR spec example" do
    data = Bytes[32, 91, 11, 120, 209, 114, 220, 77, 67, 64, 236, 17, 236, 17, 236, 17]
    Hotdish::Auth::QR::ReedSolomon.remainder(data, 10).should eq(Bytes[196, 35, 39, 119, 235, 215, 231, 226, 93, 23])
  end

  it "pads data codewords for the smallest version that fits" do
    version = Hotdish::Auth::QR::VERSIONS.first
    words = Hotdish::Auth::QR.data_codewords(version, "HELLO WORLD".to_slice)
    words.size.should eq(16)
    words[0].should eq(0x40 | (11 >> 4))
  end

  it "uses the published format and version bit strings" do
    version = Hotdish::Auth::QR::VERSIONS.first
    matrix = Hotdish::Auth::QR::Matrix.new(version, Bytes.new(26))
    matrix.format_bits(0).should eq(0b101010000010010)
    matrix.format_bits(1).should eq(0b101000100100101)
    seven = Hotdish::Auth::QR::Matrix.new(Hotdish::Auth::QR::VERSIONS[6], Bytes.new(196))
    seven.version_bits.should eq(0b000111110010010100)
  end

  it "picks the version from the payload size" do
    Hotdish::Auth::QR.encode("hi").size.should eq(21)
    Hotdish::Auth::QR.encode("x" * 15).size.should eq(25)
    Hotdish::Auth::QR.encode("x" * 213).size.should eq(57)
  end

  it "draws finder patterns in three corners and the fixed dark module" do
    modules = Hotdish::Auth::QR.encode("otpauth://totp/Hotdish:admin?secret=ABCDEFGHIJKLMNOP&issuer=Hotdish")
    size = modules.size
    [{0, 0}, {size - 7, 0}, {0, size - 7}].each do |(x, y)|
      7.times do |index|
        modules[y][x + index].should be_true
        modules[y + 6][x + index].should be_true
        modules[y + index][x].should be_true
        modules[y + index][x + 6].should be_true
      end
      modules[y + 3][x + 3].should be_true
      modules[y + 1][x + 1].should be_false
    end
    modules[size - 8][8].should be_true
  end

  it "refuses payloads that do not fit" do
    expect_raises(Hotdish::Auth::QR::TooLong) { Hotdish::Auth::QR.encode("x" * 214) }
  end

  it "renders an svg with a white background and one dark path" do
    svg = Hotdish::Auth::QR.svg("hello", "a <label>")
    svg.should start_with("<svg ")
    svg.should contain(%(viewBox="0 0 29 29"))
    svg.should contain("a &lt;label&gt;")
    svg.scan("<path").size.should eq(1)
  end
end
