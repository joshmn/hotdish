require "../spec_helper"
require "../../src/hotdish/realtime/cast_writer"
require "./support/stubs"

private def lines(io : IO::Memory) : Array(String)
  io.to_s.split('\n').reject(&.empty?)
end

private class FullDisk < IO
  property full = false

  def read(slice : Bytes) : Int32
    0
  end

  def write(slice : Bytes) : Nil
    raise IO::Error.new("no space left on device") if full
  end

  def close : Nil
    raise IO::Error.new("no space left on device") if full
  end
end

describe Hotdish::Realtime::Utf8Buffer do
  it "passes complete text through" do
    buffer = Hotdish::Realtime::Utf8Buffer.new
    buffer.feed("hello".to_slice).should eq("hello")
    buffer.pending.should eq(0)
  end

  it "holds back a split two byte character" do
    buffer = Hotdish::Realtime::Utf8Buffer.new
    bytes = "café".to_slice
    buffer.feed(bytes[0, 4]).should eq("caf")
    buffer.pending.should eq(1)
    buffer.feed(bytes[4, 1]).should eq("é")
  end

  it "holds back a split four byte character across three chunks" do
    buffer = Hotdish::Realtime::Utf8Buffer.new
    bytes = "a\u{1F525}b".to_slice
    buffer.feed(bytes[0, 3]).should eq("a")
    buffer.feed(bytes[3, 1]).should eq("")
    buffer.feed(bytes[4, 2]).should eq("\u{1F525}b")
  end

  it "replaces invalid bytes instead of failing" do
    buffer = Hotdish::Realtime::Utf8Buffer.new
    buffer.feed(Bytes[0x61, 0xFF, 0x62]).should eq("a�b")
  end

  it "flushes a dangling lead byte as a replacement" do
    buffer = Hotdish::Realtime::Utf8Buffer.new
    buffer.feed(Bytes[0x61, 0xE2, 0x82]).should eq("a")
    flushed = buffer.flush
    flushed.valid_encoding?.should be_true
    flushed.should_not be_empty
    buffer.pending.should eq(0)
  end
end

describe Hotdish::Realtime::CastWriter do
  it "writes an asciicast v2 header" do
    io = IO::Memory.new
    clock = RealtimeSpec::FakeClock.new
    Hotdish::Realtime::CastWriter.new(io, 120, 40, "web01 ssh", 1_700_000_000_i64, clock.clock)
    header = JSON.parse(lines(io).first)
    header["version"].as_i.should eq(2)
    header["width"].as_i.should eq(120)
    header["height"].as_i.should eq(40)
    header["timestamp"].as_i64.should eq(1_700_000_000_i64)
    header["title"].as_s.should eq("web01 ssh")
    header["env"]["TERM"].as_s.should eq("xterm-256color")
  end

  it "writes output events with elapsed seconds" do
    io = IO::Memory.new
    clock = RealtimeSpec::FakeClock.new
    writer = Hotdish::Realtime::CastWriter.new(io, 80, 24, "t", 0_i64, clock.clock)
    clock.advance(1500.milliseconds)
    writer.output("hello\r\n".to_slice)
    clock.advance(250.milliseconds)
    writer.output("world".to_slice)
    events = lines(io)[1..].map { |line| JSON.parse(line) }
    events.size.should eq(2)
    events[0][0].as_f.should eq(1.5)
    events[0][1].as_s.should eq("o")
    events[0][2].as_s.should eq("hello\r\n")
    events[1][0].as_f.should eq(1.75)
    events[1][2].as_s.should eq("world")
  end

  it "buffers incomplete utf8 sequences between chunks" do
    io = IO::Memory.new
    clock = RealtimeSpec::FakeClock.new
    writer = Hotdish::Realtime::CastWriter.new(io, 80, 24, "t", 0_i64, clock.clock)
    bytes = "ü€".to_slice
    writer.output(bytes[0, 3])
    writer.output(bytes[3, 2])
    events = lines(io)[1..].map { |line| JSON.parse(line) }
    events.map(&.[2].as_s).join.should eq("ü€")
    events.all?(&.[2].as_s.valid_encoding?).should be_true
  end

  it "escapes control characters into valid json" do
    io = IO::Memory.new
    clock = RealtimeSpec::FakeClock.new
    writer = Hotdish::Realtime::CastWriter.new(io, 80, 24, "t", 0_i64, clock.clock)
    writer.output("\e[31mred\e[0m\r\n\"q\"".to_slice)
    JSON.parse(lines(io)[1])[2].as_s.should eq("\e[31mred\e[0m\r\n\"q\"")
  end

  it "stops writing at the cap with a marker event" do
    io = IO::Memory.new
    clock = RealtimeSpec::FakeClock.new
    writer = Hotdish::Realtime::CastWriter.new(io, 80, 24, "t", 0_i64, clock.clock, 2000_i64)
    200.times { writer.output("abcdefghij".to_slice) }
    writer.truncated?.should be_true
    io.size.should be <= 2000
    writer.output("more".to_slice)
    before = io.size
    writer.output("more".to_slice)
    io.size.should eq(before)
    last = JSON.parse(lines(io).last)
    last[1].as_s.should eq("m")
    last[2].as_s.should contain("cut off")
  end

  it "records resizes" do
    io = IO::Memory.new
    clock = RealtimeSpec::FakeClock.new
    writer = Hotdish::Realtime::CastWriter.new(io, 80, 24, "t", 0_i64, clock.clock)
    clock.advance(2.seconds)
    writer.resize(132, 43)
    event = JSON.parse(lines(io)[1])
    event[1].as_s.should eq("r")
    event[2].as_s.should eq("132x43")
    writer.cols.should eq(132)
  end

  it "flushes buffered bytes on close and ignores later writes" do
    io = IO::Memory.new
    clock = RealtimeSpec::FakeClock.new
    writer = Hotdish::Realtime::CastWriter.new(io, 80, 24, "t", 0_i64, clock.clock)
    writer.output(Bytes[0x61, 0xE2])
    writer.close
    writer.closed?.should be_true
    writer.output("late".to_slice)
    lines(io).size.should eq(3)
    JSON.parse(lines(io).last)[2].as_s.should eq("�")
  end

  it "stops recording instead of raising when the disk is full" do
    io = FullDisk.new
    writer = Hotdish::Realtime::CastWriter.new(io, 80, 24, "t", 0_i64, RealtimeSpec::FakeClock.new.clock)
    io.full = true
    writer.output("hello".to_slice)
    writer.resize(100, 30)
    writer.truncated?.should be_true
    writer.close
    writer.closed?.should be_true
  end
end
