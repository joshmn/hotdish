require "../spec_helper"
require "../../src/hotdish/realtime/socket"
require "./support/stubs"

private def build(hub : Hotdish::Events::Hub, sink : RealtimeSpec::FakeSink, host : RealtimeSpec::StubHost? = nil, ping : Time::Span = 25.seconds)
  resolver = ->(name : String) do
    raise Hotdish::Realtime::Error.new("no such vm") if name == "ghost"
    stub = host || RealtimeSpec::StubHost.new
    ->(offset : Int64) { stub.console_read(name, offset) }
  end
  consoles = Hotdish::Realtime::ConsoleTails.new(resolver, hub, 20.milliseconds)
  session = Hotdish::Realtime::SocketSession.new(sink, consoles, hub, 7_i64, ping)
  session.start
  {session, consoles}
end

private def host_unused(name : String, offset : Int64) : {String, Int64}
  {"", 0_i64}
end

private def subscribe(session, topic : String)
  session.handle({op: "subscribe", topic: topic}.to_json)
end

describe Hotdish::Realtime::SocketSession do
  it "delivers published messages for subscribed topics only" do
    hub = Hotdish::Events::Hub.new
    sink = RealtimeSpec::FakeSink.new
    session, _ = build(hub, sink)
    subscribe(session, "vm:web01")
    hub.publish("vm:web01", "stats", {cpu_percent: 12.5})
    hub.publish("vm:other", "stats", {cpu_percent: 1.0})
    RealtimeSpec.eventually { sink.texts.size == 1 }.should be_true
    message = JSON.parse(sink.texts.first)
    message["topic"].as_s.should eq("vm:web01")
    message["type"].as_s.should eq("stats")
    message["data"]["cpu_percent"].as_f.should eq(12.5)
    session.close
  end

  it "delivers join status so the add-a-host page can follow a command" do
    hub = Hotdish::Events::Hub.new
    sink = RealtimeSpec::FakeSink.new
    session, _ = build(hub, sink)
    subscribe(session, "join:42")
    hub.publish("join:42", "status", {status: "running", job_id: 9})
    RealtimeSpec.eventually { sink.texts.size == 1 }.should be_true
    JSON.parse(sink.texts.first)["data"]["job_id"].as_i.should eq(9)
    session.topics.should contain("join:42")
    Hotdish::Realtime::SocketSession::TOPIC_PATTERN.matches?("join:").should be_false
    session.close
  end

  it "stops delivering after unsubscribe" do
    hub = Hotdish::Events::Hub.new
    sink = RealtimeSpec::FakeSink.new
    session, _ = build(hub, sink)
    subscribe(session, "job:5")
    session.handle(%({"op":"unsubscribe","topic":"job:5"}))
    hub.publish("job:5", "log", {line: "x"})
    sleep 30.milliseconds
    sink.texts.should be_empty
    session.topics.should be_empty
    session.close
  end

  it "ignores duplicate subscriptions" do
    hub = Hotdish::Events::Hub.new
    sink = RealtimeSpec::FakeSink.new
    session, _ = build(hub, sink)
    2.times { subscribe(session, "alerts") }
    hub.publish("alerts", "firing", {id: 1})
    RealtimeSpec.eventually { sink.texts.size >= 1 }.should be_true
    sleep 30.milliseconds
    sink.texts.size.should eq(1)
    session.close
  end

  it "accepts every topic shape from the contract" do
    hub = Hotdish::Events::Hub.new
    sink = RealtimeSpec::FakeSink.new
    session, _ = build(hub, sink)
    ["host:1", "vm:web-01.lan", "job:42", "alerts"].each { |topic| subscribe(session, topic) }
    session.topics.size.should eq(4)
    sink.texts.should be_empty
    session.close
  end

  it "rejects malformed topics" do
    hub = Hotdish::Events::Hub.new
    sink = RealtimeSpec::FakeSink.new
    session, _ = build(hub, sink)
    ["", "vm:", "vm:a b", "nope:1", "vm:../x", "alerts:1"].each { |topic| subscribe(session, topic) }
    session.topics.should be_empty
    sink.json("error").size.should eq(6)
    session.close
  end

  it "replies with an error for bad json, unknown ops and missing topics" do
    hub = Hotdish::Events::Hub.new
    sink = RealtimeSpec::FakeSink.new
    session, _ = build(hub, sink)
    session.handle("not json")
    session.handle("[1,2]")
    session.handle(%({"op":"dance","topic":"vm:a"}))
    session.handle(%({"op":"subscribe"}))
    messages = sink.json("error")
    messages.size.should eq(4)
    messages.map(&.["data"]["message"].as_s).should eq(["message isn't valid JSON", "message isn't valid JSON", "unknown op, use subscribe, unsubscribe or ping", "subscribe needs a topic"])
    session.close
  end

  it "rejects oversized messages" do
    hub = Hotdish::Events::Hub.new
    sink = RealtimeSpec::FakeSink.new
    session, _ = build(hub, sink)
    session.handle("x" * 5000)
    sink.json("error").first["data"]["message"].as_s.should eq("message is over 4096 bytes")
    session.close
  end

  it "caps the number of topics" do
    hub = Hotdish::Events::Hub.new
    sink = RealtimeSpec::FakeSink.new
    session, _ = build(hub, sink)
    (Hotdish::Realtime::SocketSession::MAX_TOPICS + 1).times { |index| subscribe(session, "job:#{index}") }
    session.topics.size.should eq(Hotdish::Realtime::SocketSession::MAX_TOPICS)
    sink.json("error").last["data"]["message"].as_s.should eq("too many topics, the limit is 256")
    session.close
  end

  it "answers ping ops" do
    hub = Hotdish::Events::Hub.new
    sink = RealtimeSpec::FakeSink.new
    session, _ = build(hub, sink)
    session.handle(%({"op":"ping"}))
    sink.json("pong").size.should eq(1)
    session.close
  end

  it "removes its hub subscription on close" do
    hub = Hotdish::Events::Hub.new
    sink = RealtimeSpec::FakeSink.new
    session, _ = build(hub, sink)
    subscribe(session, "vm:web01")
    hub.subscriber_count("vm:web01").should eq(1)
    session.close
    hub.subscriber_count("vm:web01").should eq(0)
    session.closed?.should be_true
    session.close
  end

  it "sends websocket pings on the interval and stops after close" do
    hub = Hotdish::Events::Hub.new
    sink = RealtimeSpec::FakeSink.new
    session, _ = build(hub, sink, ping: 20.milliseconds)
    RealtimeSpec.eventually { sink.pings >= 2 }.should be_true
    session.close
    sleep 10.milliseconds
    count = sink.pings
    sleep 60.milliseconds
    sink.pings.should eq(count)
  end

  it "shuts the socket down when the web session is gone" do
    hub = Hotdish::Events::Hub.new
    sink = RealtimeSpec::FakeSink.new
    alive = true
    consoles = Hotdish::Realtime::ConsoleTails.new(->(name : String) { ->(offset : Int64) { host_unused(name, offset) } }, hub)
    session = Hotdish::Realtime::SocketSession.new(sink, consoles, hub, 7_i64, 1.hour, -> { alive }, 10.milliseconds)
    session.start
    sleep 40.milliseconds
    sink.closed?.should be_false
    alive = false
    RealtimeSpec.eventually { sink.closed? }.should be_true
    sink.close_reason.should eq("signed out")
    session.closed?.should be_true
  end

  it "closes the sink when shut down for a session" do
    hub = Hotdish::Events::Hub.new
    sink = RealtimeSpec::FakeSink.new
    session, _ = build(hub, sink)
    Hotdish::Realtime::Connections.close_for_session(7_i64, "signed out").should eq(1)
    sink.close_code.should eq(1001)
    sink.close_reason.should eq("signed out")
    session.closed?.should be_true
  end

  it "does not close sessions that belong to someone else" do
    hub = Hotdish::Events::Hub.new
    sink = RealtimeSpec::FakeSink.new
    session, _ = build(hub, sink)
    Hotdish::Realtime::Connections.close_for_session(99_i64).should eq(0)
    sink.closed?.should be_false
    session.close
  end

  describe "console topics" do
    it "sends the backlog to the new socket only and then live chunks" do
      hub = Hotdish::Events::Hub.new
      host = RealtimeSpec::StubHost.new
      host.log = "boot line one\nboot line two\n"
      first_sink = RealtimeSpec::FakeSink.new
      first, consoles = build(hub, first_sink, host)
      subscribe(first, "console:web01")
      RealtimeSpec.eventually { first_sink.texts.size == 1 }.should be_true
      JSON.parse(first_sink.texts.first)["data"]["text"].as_s.should eq("boot line one\nboot line two\n")

      second_sink = RealtimeSpec::FakeSink.new
      second = Hotdish::Realtime::SocketSession.new(second_sink, consoles, hub)
      second.start
      subscribe(second, "console:web01")
      RealtimeSpec.eventually { second_sink.texts.size == 1 }.should be_true
      first_sink.texts.size.should eq(1)

      host.log += "login:\n"
      RealtimeSpec.eventually { first_sink.texts.size == 2 && second_sink.texts.size == 2 }.should be_true
      JSON.parse(first_sink.texts.last)["data"]["text"].as_s.should eq("login:\n")
      first.close
      second.close
    end

    it "reports unknown vms as an error on that topic" do
      hub = Hotdish::Events::Hub.new
      sink = RealtimeSpec::FakeSink.new
      session, consoles = build(hub, sink)
      subscribe(session, "console:ghost")
      session.topics.should be_empty
      consoles.count.should eq(0)
      sink.json("error").first["topic"].as_s.should eq("console:ghost")
      session.close
    end

    it "reports host failures and leaves nothing running" do
      hub = Hotdish::Events::Hub.new
      host = RealtimeSpec::StubHost.new
      host.fail_reads = true
      sink = RealtimeSpec::FakeSink.new
      session, consoles = build(hub, sink, host)
      subscribe(session, "console:web01")
      session.topics.should be_empty
      consoles.count.should eq(0)
      sink.json("error").size.should eq(1)
      session.close
    end

    it "stops the tail when the last socket leaves" do
      hub = Hotdish::Events::Hub.new
      host = RealtimeSpec::StubHost.new
      host.log = "x"
      sink = RealtimeSpec::FakeSink.new
      session, consoles = build(hub, sink, host)
      subscribe(session, "console:web01")
      consoles.active("web01").should be_true
      session.handle(%({"op":"unsubscribe","topic":"console:web01"}))
      consoles.active("web01").should be_false
      hub.subscriber_count("console:web01").should eq(0)
      session.close
    end

    it "stops the tail when a socket closes without unsubscribing" do
      hub = Hotdish::Events::Hub.new
      host = RealtimeSpec::StubHost.new
      sink = RealtimeSpec::FakeSink.new
      session, consoles = build(hub, sink, host)
      subscribe(session, "console:web01")
      consoles.count.should eq(1)
      session.close
      consoles.count.should eq(0)
    end
  end
end
