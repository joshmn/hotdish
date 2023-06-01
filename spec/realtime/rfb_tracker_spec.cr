require "../spec_helper"
require "../../src/hotdish/realtime/rfb_tracker"

private def handshake(tracker : Hotdish::Realtime::RfbClientTracker, security : UInt8 = 1_u8) : Nil
  tracker.feed("RFB 003.008\n".to_slice)
  tracker.feed(Bytes[security])
  tracker.feed(Bytes.new(16, 0_u8)) if security == 2_u8
  tracker.feed(Bytes[1_u8])
end

private def key_event : Bytes
  Bytes[4_u8, 1_u8, 0_u8, 0_u8, 0_u8, 0_u8, 0_u8, 97_u8]
end

private def pointer_event : Bytes
  Bytes[5_u8, 0_u8, 0_u8, 10_u8, 0_u8, 10_u8]
end

private def update_request : Bytes
  Bytes[3_u8, 1_u8, 0_u8, 0_u8, 0_u8, 0_u8, 3_u8, 0_u8, 2_u8, 0_u8]
end

private def set_encodings(count : Int32) : Bytes
  bytes = Bytes.new(4 + 4 * count, 0_u8)
  bytes[0] = 2_u8
  bytes[3] = count.to_u8
  bytes
end

describe Hotdish::Realtime::RfbClientTracker do
  it "ignores the handshake itself" do
    tracker = Hotdish::Realtime::RfbClientTracker.new
    tracker.feed("RFB 003.008\n".to_slice).should be_false
    tracker.feed(Bytes[1_u8]).should be_false
    tracker.feed(Bytes[1_u8]).should be_false
    tracker.phase.messages?.should be_true
  end

  it "handles vnc authentication responses" do
    tracker = Hotdish::Realtime::RfbClientTracker.new
    handshake(tracker, 2_u8)
    tracker.phase.messages?.should be_true
  end

  it "does not count protocol only traffic as activity" do
    tracker = Hotdish::Realtime::RfbClientTracker.new
    handshake(tracker)
    tracker.feed(Bytes.new(20, 0_u8)).should be_false
    tracker.feed(set_encodings(5)).should be_false
    20.times { tracker.feed(update_request).should be_false }
    tracker.feed(Bytes[150_u8, 1_u8, 0_u8, 0_u8, 0_u8, 0_u8, 0_u8, 0_u8, 0_u8, 0_u8]).should be_false
    tracker.phase.messages?.should be_true
  end

  it "counts key and pointer events" do
    tracker = Hotdish::Realtime::RfbClientTracker.new
    handshake(tracker)
    tracker.feed(key_event).should be_true
    tracker.feed(pointer_event).should be_true
    tracker.feed(update_request).should be_false
  end

  it "finds an input event hidden behind protocol messages in one chunk" do
    tracker = Hotdish::Realtime::RfbClientTracker.new
    handshake(tracker)
    chunk = IO::Memory.new
    chunk.write(update_request)
    chunk.write(set_encodings(2))
    chunk.write(pointer_event)
    tracker.feed(chunk.to_slice).should be_true
  end

  it "reassembles messages split across chunks" do
    tracker = Hotdish::Realtime::RfbClientTracker.new
    handshake(tracker)
    bytes = key_event
    tracker.feed(bytes[0, 3]).should be_false
    tracker.feed(bytes[3, 5]).should be_true
  end

  it "skips client cut text by its length" do
    tracker = Hotdish::Realtime::RfbClientTracker.new
    handshake(tracker)
    cut = Bytes[6_u8, 0_u8, 0_u8, 0_u8, 0_u8, 0_u8, 0_u8, 3_u8, 4_u8, 4_u8, 4_u8]
    tracker.feed(cut).should be_false
    tracker.feed(pointer_event).should be_true
  end

  it "fails open on security types it cannot follow" do
    tracker = Hotdish::Realtime::RfbClientTracker.new
    tracker.feed("RFB 003.008\n".to_slice)
    tracker.feed(Bytes[19_u8]).should be_true
    tracker.feed(Bytes[1_u8, 2_u8]).should be_true
    tracker.phase.opaque?.should be_true
  end

  it "fails open on unknown message types" do
    tracker = Hotdish::Realtime::RfbClientTracker.new
    handshake(tracker)
    tracker.feed(Bytes[99_u8, 0_u8]).should be_true
    tracker.phase.opaque?.should be_true
  end

  it "fails open on a garbage version string" do
    tracker = Hotdish::Realtime::RfbClientTracker.new
    tracker.feed("HTTP/1.1 200 OK".to_slice).should be_true
  end
end
