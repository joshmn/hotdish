require "./remote_helper"

alias AProtocol = Hotdish::Remote::Protocol

def watch_rig(host_id : Int64 = 2_i64, deadman : String = "https://hc.example/ping")
  rig = SpecSupport::AgentRig.new(host_id)
  config = Hotdish::Remote::AgentConfig.new(
    [] of Hotdish::Remote::AgentSchedule, nil, "", [Hotdish::Remote::AgentChannel.new("ops", "webhook", "generic", "https://hooks.example/x")], nil,
    Hotdish::Remote::AgentDeadMan.new(deadman, 60),
    [Hotdish::Remote::AgentRule.new("host_disk", 85.0, 0, true), Hotdish::Remote::AgentRule.new("panel_unreachable", 24.0, 0, true)],
    [Hotdish::Remote::AgentHostRef.new(2_i64, "rack"), Hotdish::Remote::AgentHostRef.new(3_i64, "shelf")], 1, 6)
  rig.client.configs.save(config)
  {rig, rig.client.watch}
end

def agent_answer(controller : Hotdish::Remote::Transport, id : String) : AProtocol::Response | AProtocol::ErrorFrame
  10.times do
    frame = SpecSupport.read_frame(controller)
    case frame
    when AProtocol::Response   then return frame if frame.id == id
    when AProtocol::ErrorFrame then return frame if frame.id == id
    end
  end
  raise "no answer for #{id}"
end

describe Hotdish::Remote::Agent do
  describe "hello and requests" do
    it "opens with a hello carrying version, id and last acked seq" do
      rig = SpecSupport::AgentRig.new
      rig.client.events.acknowledge(rig.client.events.insert("alert", "{}"))
      controller = rig.connect
      hello = SpecSupport.read_frame(controller).as(AProtocol::Hello)
      hello.host_id.should eq(2)
      hello.host_name.should eq("rack")
      hello.version.should eq(Hotdish::VERSION)
      hello.last_acked_seq.should eq(1)
    end

    it "answers a request through the wrapped host" do
      rig = SpecSupport::AgentRig.new
      controller = rig.connect
      SpecSupport.read_frame(controller)
      controller.send(AProtocol.request("journal", {lines: 7}, "r1"))
      response = SpecSupport.read_frame(controller).as(AProtocol::Response)
      response.id.should eq("r1")
      response.result.as_s.should eq("journal 7")
    end

    it "returns an error frame for unknown methods and host errors" do
      rig = SpecSupport::AgentRig.new
      controller = rig.connect
      SpecSupport.read_frame(controller)
      controller.send(AProtocol.request("bogus", nil, "r1"))
      error = SpecSupport.read_frame(controller).as(AProtocol::ErrorFrame)
      error.code.should eq "error"
      error.message.should eq "unknown method bogus"
      controller.send(AProtocol.request("power", {name: "ghost", action: Hotdish::HostTypes::PowerAction::Start}, "r2"))
      error = SpecSupport.read_frame(controller).as(AProtocol::ErrorFrame)
      error.code.should eq("not_found")
      error.id.should eq("r2")
    end

    it "never runs a retried command twice" do
      rig = SpecSupport::AgentRig.new
      controller = rig.connect
      SpecSupport.read_frame(controller)
      2.times do
        controller.send(AProtocol.request("exec", {name: "web01", argv: ["uptime"], input: nil, timeout_seconds: 5.0}, "same-id"))
        SpecSupport.read_frame(controller).as(AProtocol::Response).id.should eq("same-id")
      end
      rig.host.calls.count(&.starts_with?("exec")).should eq(1)
    end

    it "answers pings and closes a quiet connection" do
      rig = SpecSupport::AgentRig.new
      controller = rig.connect
      SpecSupport.read_frame(controller)
      controller.send(AProtocol::Ping.new(5_i64))
      SpecSupport.read_frame(controller).as(AProtocol::Pong).ts.should eq(5)
    end

    it "says it can restore from links and runs restore_urls only with links and no keys" do
      rig = SpecSupport::AgentRig.new
      controller = rig.connect
      SpecSupport.read_frame(controller)
      controller.send(AProtocol.request("restore_urls_ready", nil, "ready"))
      SpecSupport.read_frame(controller).as(AProtocol::Response).result.as_bool.should be_true
      urls = Hotdish::HostTypes::RestoreUrls.new({"manifest.json" => "https://bkt.example/m?X-Amz-Signature=abc"}, 1_i64)
      keys = Hotdish::HostTypes::S3Target.new("e", "r", "b", "p", "a", "s", false)
      base = Hotdish::HostTypes::RestoreRequest.new(Hotdish::HostTypes::RestoreMode::AsNew, "web01", "web02", "p/", nil, "AGE", nil, 1, 512_i64, "x", "kvm", "abc", 10_i64, 20_i64, 30_i64)
      [base, base.copy_with(s3: keys, urls: urls)].each_with_index do |bad, index|
        controller.send(AProtocol.request("restore_urls", {job_id: 40_i64 + index, request: bad}, "bad#{index}"))
        frame = agent_answer(controller, "bad#{index}").as(AProtocol::ErrorFrame)
        frame.message.should contain("without download links")
      end
      rig.host.restores.should be_empty
      controller.send(AProtocol.request("restore_urls", {job_id: 50_i64, request: base.copy_with(urls: urls)}, "good"))
      agent_answer(controller, "good").should be_a(AProtocol::Response)
      rig.host.restores.size.should eq(1)
      rig.host.restores.first.urls.should eq(urls)
      rig.host.restores.first.s3.should be_nil
    end
  end

  it "keeps what guest commands print encrypted on the host" do
    rig = SpecSupport::AgentRig.new
    controller = rig.connect
    SpecSupport.read_frame(controller)
    controller.send(AProtocol.request("exec", {name: "web01", argv: ["echo", "hunter2"], input: nil, timeout_seconds: 5.0}, "run1"))
    agent_answer(controller, "run1").as(AProtocol::Response).result.to_json.should contain("hunter2")
    SpecSupport.eventually { rig.client.commands.raw("run1") }
    rig.client.commands.raw("run1").not_nil!.should_not contain("hunter2")
    rig.client.commands.stored("run1").not_nil!.should contain("hunter2")
  end

  it "won't log in to a mail server without encryption" do
    smtp = Hotdish::Remote::AgentSmtp.new("mail.test", 25, "none", "hotdish", "secret", "panel@example.com", ["josh@example.com"])
    channel = Hotdish::Remote::AgentChannel.new("Mail", "email", "", "")
    expect_raises(Hotdish::Remote::Error, /needs encryption/) { Hotdish::Remote::Agent::ChannelNotifier.new.email(smtp, channel, "down", "it's down") }
  end

  describe Hotdish::Remote::Agent::CommandStore do
    it "claims once, returns stored responses and expires after 24 hours" do
      store = Hotdish::Remote::Agent::CommandStore.new(SpecSupport.agent_database)
      store.claim("a", 100_i64).should eq(:new)
      store.claim("a", 100_i64).should eq(:pending)
      store.finish("a", "stored")
      store.claim("a", 100_i64).should eq(:done)
      store.stored("a").should eq("stored")
      store.purge(100_i64 + 24 * 3600 - 1).should eq(0)
      store.purge(100_i64 + 24 * 3600 + 1).should eq(1)
      store.claim("a", 200_i64).should eq(:new)
    end

    it "turns commands that died with the process into error responses" do
      store = Hotdish::Remote::Agent::CommandStore.new(SpecSupport.agent_database)
      store.claim("a")
      store.interrupt_pending.should eq(1)
      store.claim("a").should eq(:done)
      store.stored("a").not_nil!.should contain("restarted")
    end
  end

  describe Hotdish::Remote::Agent::EventStore do
    it "persists, acknowledges and remembers the highest acked seq" do
      store = Hotdish::Remote::Agent::EventStore.new(SpecSupport.agent_database)
      first = store.insert("job", "{}")
      second = store.insert("alert", "{}")
      store.pending_count.should eq(2)
      store.acknowledge(second)
      store.acknowledge(first)
      store.pending_count.should eq(0)
      store.last_acked_seq.should eq(second)
    end

    it "applies retention per kind" do
      store = Hotdish::Remote::Agent::EventStore.new(SpecSupport.agent_database)
      now = 100_i64 * 86400
      store.insert("job", "{}", now - 29 * 86400)
      store.insert("job", "{}", now - 31 * 86400)
      store.insert("alert", "{}", now - 31 * 86400)
      store.insert("audit", "{}", now - 1 * 86400)
      store.insert("metric", "{}", now - 6 * 86400)
      store.insert("metric", "{}", now - 8 * 86400)
      store.purge(now).should eq(3)
      store.pending_count.should eq(3)
    end

    it "orders replay with job, alert and audit first, then metrics oldest first" do
      rig = SpecSupport::AgentRig.new
      client = rig.client
      client.emit("metric", {n: 1})
      client.emit("alert", {n: 2})
      client.emit("metric", {n: 3})
      client.emit("audit", {n: 4})
      client.emit("job", {n: 5})
      controller = rig.connect
      SpecSupport.read_frame(controller)
      controller.send(AProtocol.request("replay", {from_seq: 0}, "replay-1"))
      order = [] of Int64
      loop do
        frame = SpecSupport.read_frame(controller)
        case frame
        when AProtocol::Event    then order << frame.seq
        when AProtocol::Response then break
        end
      end
      order.should eq([2_i64, 4_i64, 5_i64, 1_i64, 3_i64])
    end

    it "keeps events until acknowledged and resends them on the next replay" do
      rig = SpecSupport::AgentRig.new
      rig.client.emit("alert", {n: 1})
      rig.client.emit("alert", {n: 2})
      controller = rig.connect
      SpecSupport.read_frame(controller)
      controller.send(AProtocol.request("replay", {from_seq: 0}, "replay-1"))
      seqs = [] of Int64
      loop do
        frame = SpecSupport.read_frame(controller)
        seqs << frame.as(AProtocol::Event).seq if frame.is_a?(AProtocol::Event)
        break if frame.is_a?(AProtocol::Response)
      end
      controller.send(AProtocol::Ack.new(seqs.first))
      SpecSupport.eventually { rig.client.events.pending_count == 1 }
      rig.client.events.last_acked_seq.should eq(seqs.first)
    end

    it "sends events live as they are emitted while connected" do
      rig = SpecSupport::AgentRig.new
      controller = rig.connect
      SpecSupport.read_frame(controller)
      SpecSupport.eventually { rig.client.connected? }
      controller.send(AProtocol.request("replay", {from_seq: 0}))
      SpecSupport.read_frame(controller).should be_a(AProtocol::Response)
      seq = rig.client.emit("alert", {op: "fire"})
      event = SpecSupport.read_frame(controller).as(AProtocol::Event)
      event.seq.should eq(seq)
      event.kind.should eq("alert")
    end

    it "holds events back from the live stream until the replay has run" do
      rig = SpecSupport::AgentRig.new
      controller = rig.connect
      SpecSupport.read_frame(controller)
      SpecSupport.eventually { rig.client.connected? }
      first = rig.client.emit("alert", {op: "fire", n: 1})
      expect_raises(Hotdish::Remote::Transport::Timeout) { controller.receive(300.milliseconds) }
      controller.send(AProtocol.request("replay", {from_seq: 0}))
      frames = [] of AProtocol::Frame
      2.times { frames << SpecSupport.read_frame(controller) }
      frames.select(AProtocol::Event).map(&.as(AProtocol::Event).seq).should eq([first])
    end
  end

  describe Hotdish::Remote::Agent::Aggregator do
    it "averages samples into one minute event" do
      aggregator = Hotdish::Remote::Agent::Aggregator.new
      host = SpecSupport::TestHost.new(1_i64, "x")
      stats = host.host_stats
      first = Hotdish::Remote::Protocol::MetricLive.new(stats, [] of Hotdish::HostTypes::DomainStats, 120_i64)
      aggregator.add(first).should be_nil
      louder = Hotdish::HostTypes::HostStats.new(stats.ts, 50.0, stats.cpu_count, stats.memory_total_kb, stats.memory_used_kb, stats.load1, stats.load5, stats.load15, stats.uptime_seconds, stats.disks, stats.disk_read_bps, stats.disk_write_bps, stats.network, stats.temperatures, stats.raid, true)
      aggregator.add(Hotdish::Remote::Protocol::MetricLive.new(louder, [] of Hotdish::HostTypes::DomainStats, 122_i64)).should be_nil
      minute = aggregator.add(Hotdish::Remote::Protocol::MetricLive.new(stats, [] of Hotdish::HostTypes::DomainStats, 181_i64)).not_nil!
      minute.ts.should eq(120)
      minute.series["host"]["cpu"].avg.should eq(31.25)
      minute.series["host"]["cpu"].max.should eq(50.0)
    end
  end

  describe Hotdish::Remote::Agent::Backoff do
    it "grows from one second to five with jitter and resets" do
      backoff = Hotdish::Remote::Agent::Backoff.new(-> { 0.5 })
      delays = 8.times.map { backoff.next.total_seconds }.to_a
      delays.first.should eq(1.0)
      delays.should eq(delays.sort)
      delays.last.should eq(5.0)
      backoff.reset
      backoff.next.total_seconds.should eq(1.0)
      jittery = Hotdish::Remote::Agent::Backoff.new
      20.times { jittery.next.total_seconds.should be <= 5.0 }
    end
  end

  describe Hotdish::Remote::Agent::ConfigStore do
    it "stores the synced config encrypted at rest" do
      database = SpecSupport.agent_database
      box = Hotdish::SecretBox.new(Random::Secure.random_bytes(32))
      store = Hotdish::Remote::Agent::ConfigStore.new(database, box)
      s3 = Hotdish::HostTypes::S3Target.new("https://s3.example", "us-east-1", "bucket", "hotdish", "AKIAEXAMPLE", "very-secret-key", false)
      config = Hotdish::Remote::AgentConfig.new([] of Hotdish::Remote::AgentSchedule, s3, "age1abc", [] of Hotdish::Remote::AgentChannel, nil, nil, [] of Hotdish::Remote::AgentRule, [Hotdish::Remote::AgentHostRef.new(2_i64, "rack")], 1, 6)
      store.save(config)
      raw = database.reader.query_one("SELECT value FROM state WHERE key = 'config'", as: String)
      raw.should_not contain("very-secret-key")
      reloaded = Hotdish::Remote::Agent::ConfigStore.new(database, box).load.not_nil!
      reloaded.s3.not_nil!.secret_key.should eq("very-secret-key")
      reloaded.lowest_host_id.should eq(2)
      Hotdish::Remote::Agent::ConfigStore.new(database, Hotdish::SecretBox.new(Random::Secure.random_bytes(32))).load.should be_nil
    end
  end

  describe Hotdish::Remote::Agent::Watch do
    it "alerts once after 24 hours offline, repeats daily, and sends a resolved message" do
      rig, watch = watch_rig
      watch.disconnected!(1_000_000_i64)
      watch.tick(1_000_000_i64 + 23 * 3600)
      rig.notifier.sent.should be_empty
      watch.tick(1_000_000_i64 + 24 * 3600)
      rig.notifier.sent.size.should eq(1)
      rig.notifier.sent.first[0].should contain("Panel unreachable")
      watch.tick(1_000_000_i64 + 30 * 3600)
      rig.notifier.sent.size.should eq(1)
      watch.tick(1_000_000_i64 + 49 * 3600)
      rig.notifier.sent.size.should eq(2)
      watch.connected!(1_000_000_i64 + 50 * 3600)
      rig.notifier.sent.size.should eq(3)
      rig.notifier.sent.last[2].should eq("resolved")
      watch.connected!(1_000_000_i64 + 51 * 3600)
      rig.notifier.sent.size.should eq(3)
    end

    it "stays quiet when it is not the lowest host id" do
      rig, watch = watch_rig(3_i64)
      watch.disconnected!(1_000_000_i64)
      watch.tick(1_000_000_i64 + 48 * 3600)
      rig.notifier.sent.should be_empty
    end

    it "never pings a dead man url, even one an old panel synced" do
      hits = 0
      server = HTTP::Server.new { |context| hits += 1; context.response.print "ok" }
      address = server.bind_tcp("127.0.0.1", 0)
      spawn { server.listen }
      Fiber.yield
      begin
        rig, watch = watch_rig(deadman: "http://127.0.0.1:#{address.port}/ping")
        watch.tick(1000_i64)
        watch.tick(1061_i64)
        watch.tick(1122_i64)
        sleep 50.milliseconds
        hits.should eq(0)
        rig.notifier.sent.should be_empty
      ensure
        server.close
      end
    end

    it "still warns about an unreachable panel when the synced dead man url is empty" do
      rig, watch = watch_rig(deadman: "")
      watch.disconnected!(1_000_000_i64)
      watch.tick(1_000_000_i64 + 25 * 3600)
      rig.notifier.sent.size.should eq(1)
      rig.notifier.sent.first[0].should contain("Panel unreachable")
    end

    it "raises critical host alerts as events and resolves them" do
      rig, watch = watch_rig
      base = SpecSupport::TestHost.new(1_i64, "x").host_stats
      full = Hotdish::HostTypes::HostStats.new(base.ts, 1.0, 4, 100_i64, 10_i64, 0.1, 0.1, 0.1, 1_i64, [Hotdish::HostTypes::DiskUsage.new("/", "sda", 100_i64, 95_i64)], 0_i64, 0_i64, [] of Hotdish::HostTypes::NetRate, [] of Hotdish::HostTypes::Temperature, [] of Hotdish::HostTypes::RaidArray, true)
      watch.evaluate(full, 10_i64)
      watch.evaluate(full, 20_i64)
      watch.evaluate(base, 30_i64)
      rows = rig.client.events.newer(0_i64, 10).map { |row| AProtocol::AlertEvent.from_json(row.payload) }
      rows.map(&.op).should eq(["fire", "resolve"])
      rows.first.rule_key.should eq("host_disk")
    end
  end
end
