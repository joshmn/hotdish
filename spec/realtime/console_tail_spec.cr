require "../spec_helper"
require "../../src/hotdish/realtime/console_tail"
require "./support/stubs"

private def reader_for(host : RealtimeSpec::StubHost) : Hotdish::Realtime::ConsoleTail::Reader
  ->(offset : Int64) { host.console_read("web01", offset) }
end

private def collect(hub : Hotdish::Events::Hub, topic : String) : Hotdish::Events::Subscription
  subscription = hub.subscribe
  subscription
end

private def drain(subscription : Hotdish::Events::Subscription) : Array(String)
  texts = [] of String
  loop do
    select
    when message = subscription.channel.receive?
      break unless message
      texts << JSON.parse(message)["data"]["text"].as_s
    else
      break
    end
  end
  texts
end

describe Hotdish::Realtime::ConsoleTail do
  it "primes from offset zero and tracks the returned offset" do
    hub = Hotdish::Events::Hub.new
    host = RealtimeSpec::StubHost.new
    host.log = "abc"
    tail = Hotdish::Realtime::ConsoleTail.new("web01", reader_for(host), hub, 1.hour)
    subscription = collect(hub, "console:web01")
    tail.attach(subscription)
    host.reads.should eq([-65536_i64])
    tail.offset.should eq(3_i64)
    host.log = "abcdef"
    tail.poll_once
    host.reads.should eq([-65536_i64, 3_i64])
    tail.offset.should eq(6_i64)
    drain(subscription).should eq(["abc", "def"])
    tail.stop
  end

  it "publishes nothing when the log has not grown" do
    hub = Hotdish::Events::Hub.new
    host = RealtimeSpec::StubHost.new
    host.log = "abc"
    tail = Hotdish::Realtime::ConsoleTail.new("web01", reader_for(host), hub, 1.hour)
    subscription = collect(hub, "console:web01")
    tail.attach(subscription)
    drain(subscription)
    tail.poll_once
    tail.poll_once
    drain(subscription).should be_empty
    tail.stop
  end

  it "keeps only the last 64 KB as backlog" do
    hub = Hotdish::Events::Hub.new
    host = RealtimeSpec::StubHost.new
    host.log = ("0123456789" * 10_000) + "END"
    tail = Hotdish::Realtime::ConsoleTail.new("web01", reader_for(host), hub, 1.hour)
    subscription = collect(hub, "console:web01")
    tail.attach(subscription)
    backlog = drain(subscription).first
    backlog.bytesize.should be <= 64 * 1024
    backlog.should end_with("END")
    backlog.bytesize.should be > 60 * 1024
    tail.stop
  end

  it "does not split a multibyte character when trimming the backlog" do
    hub = Hotdish::Events::Hub.new
    host = RealtimeSpec::StubHost.new
    host.log = "x" + ("€" * 30_000)
    tail = Hotdish::Realtime::ConsoleTail.new("web01", reader_for(host), hub, 1.hour)
    subscription = collect(hub, "console:web01")
    tail.attach(subscription)
    backlog = drain(subscription).first
    backlog.valid_encoding?.should be_true
    backlog.bytesize.should be <= 64 * 1024
    backlog.each_char.all? { |char| char == '€' }.should be_true
    tail.stop
  end

  it "gives later subscribers the accumulated backlog" do
    hub = Hotdish::Events::Hub.new
    host = RealtimeSpec::StubHost.new
    host.log = "one\n"
    tail = Hotdish::Realtime::ConsoleTail.new("web01", reader_for(host), hub, 1.hour)
    first = collect(hub, "console:web01")
    tail.attach(first)
    host.log = "one\ntwo\n"
    tail.poll_once
    late = collect(hub, "console:web01")
    tail.attach(late)
    drain(late).should eq(["one\ntwo\n"])
    tail.stop
  end

  it "follows a log that was truncated" do
    hub = Hotdish::Events::Hub.new
    host = RealtimeSpec::StubHost.new
    host.log = "a long first line\n"
    tail = Hotdish::Realtime::ConsoleTail.new("web01", reader_for(host), hub, 1.hour)
    subscription = collect(hub, "console:web01")
    tail.attach(subscription)
    drain(subscription)
    host.log = "new\n"
    tail.poll_once
    tail.offset.should eq(4_i64)
  end

  it "polls on its own while subscribed" do
    hub = Hotdish::Events::Hub.new
    host = RealtimeSpec::StubHost.new
    tail = Hotdish::Realtime::ConsoleTail.new("web01", reader_for(host), hub, 10.milliseconds)
    subscription = collect(hub, "console:web01")
    tail.attach(subscription)
    host.log = "hello\n"
    RealtimeSpec.eventually { host.reads.size >= 3 }.should be_true
    drain(subscription).should eq(["hello\n"])
    tail.stop
    sleep 30.milliseconds
    count = host.reads.size
    sleep 50.milliseconds
    host.reads.size.should eq(count)
  end
end

describe Hotdish::Realtime::ConsoleTails do
  it "shares one tail per vm and removes it with the last subscriber" do
    hub = Hotdish::Events::Hub.new
    host = RealtimeSpec::StubHost.new
    host.log = "hi"
    resolved = 0
    resolver = ->(name : String) do
      resolved += 1
      ->(offset : Int64) { host.console_read(name, offset) }
    end
    tails = Hotdish::Realtime::ConsoleTails.new(resolver, hub, 1.hour)
    a = collect(hub, "console:web01")
    b = collect(hub, "console:web01")
    tails.attach("web01", a)
    tails.attach("web01", b)
    resolved.should eq(1)
    hub.subscriber_count("console:web01").should eq(2)
    tails.detach("web01", a)
    tails.active("web01").should be_true
    tails.detach("web01", b)
    tails.active("web01").should be_false
    hub.subscriber_count("console:web01").should eq(0)
  end

  it "ignores detaching a subscription that never attached" do
    hub = Hotdish::Events::Hub.new
    host = RealtimeSpec::StubHost.new
    tails = Hotdish::Realtime::ConsoleTails.new(->(_name : String) { reader_for(host) }, hub, 1.hour)
    a = collect(hub, "console:web01")
    stranger = collect(hub, "console:web01")
    tails.attach("web01", a)
    tails.detach("web01", stranger)
    tails.active("web01").should be_true
    tails.detach("web01", a)
    tails.active("web01").should be_false
  end

  it "restarts cleanly after everyone left" do
    hub = Hotdish::Events::Hub.new
    host = RealtimeSpec::StubHost.new
    host.log = "x"
    tails = Hotdish::Realtime::ConsoleTails.new(->(_name : String) { reader_for(host) }, hub, 10.milliseconds)
    a = collect(hub, "console:web01")
    tails.attach("web01", a)
    tails.detach("web01", a)
    b = collect(hub, "console:web01")
    tails.attach("web01", b)
    drain(b).should eq(["x"])
    host.log = "xy"
    RealtimeSpec.eventually { host.reads.last > 0 }.should be_true
    tails.detach("web01", b)
  end

  it "does not leak a tail when the host fails" do
    hub = Hotdish::Events::Hub.new
    host = RealtimeSpec::StubHost.new
    host.fail_reads = true
    tails = Hotdish::Realtime::ConsoleTails.new(->(_name : String) { reader_for(host) }, hub, 1.hour)
    expect_raises(Hotdish::Host::Error) { tails.attach("web01", collect(hub, "console:web01")) }
    tails.count.should eq(0)
  end

  it "propagates resolver errors" do
    hub = Hotdish::Events::Hub.new
    tails = Hotdish::Realtime::ConsoleTails.new(->(_name : String) : Hotdish::Realtime::ConsoleTail::Reader { raise Hotdish::Realtime::Error.new("no such vm") }, hub, 1.hour)
    expect_raises(Hotdish::Realtime::Error) { tails.attach("ghost", collect(hub, "console:ghost")) }
    tails.count.should eq(0)
  end
end
