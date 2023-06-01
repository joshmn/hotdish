require "../spec_helper"
require "../../src/hotdish/realtime/sink"
require "./support/stubs"

describe Hotdish::Realtime::WebSocketSink do
  it "drops a client that stops reading instead of blocking forever" do
    server, client = UNIXSocket.pair
    socket = HTTP::WebSocket.new(server)
    sink = Hotdish::Realtime::WebSocketSink.new(socket, 150.milliseconds, 50.milliseconds)
    payload = Bytes.new(1024 * 1024, 65_u8)
    done = Channel(Nil).new
    spawn do
      20.times { sink.binary(payload) }
      done.send(nil)
    end
    select
    when done.receive
    when timeout(5.seconds)
      fail "sink never gave up on the stalled client"
    end
    sink.closed?.should be_true
    client.close
  end

  it "closes without waiting for an in flight write" do
    server, client = UNIXSocket.pair
    socket = HTTP::WebSocket.new(server)
    sink = Hotdish::Realtime::WebSocketSink.new(socket, 2.seconds, 50.milliseconds)
    payload = Bytes.new(1024 * 1024, 65_u8)
    spawn { 20.times { sink.binary(payload) } }
    sleep 100.milliseconds
    started = Time.monotonic
    sink.close(1000, "bye")
    (Time.monotonic - started).should be < 100.milliseconds
    sink.closed?.should be_true
    client.close
  end

  it "truncates long close reasons to fit a control frame" do
    server, client = UNIXSocket.pair
    socket = HTTP::WebSocket.new(server)
    sink = Hotdish::Realtime::WebSocketSink.new(socket)
    sink.close(1011, "e" * 400)
    sleep 50.milliseconds
    header = Bytes.new(2)
    client.read_timeout = 1.second
    client.read_fully(header)
    (header[1] & 0x7f).should be <= 125
    client.close
  end
end
