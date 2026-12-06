require "./rigs"

module OldAgent
  record Config,
    schedules : Array(Hotdish::Remote::AgentSchedule),
    s3 : Hotdish::HostTypes::S3Target?,
    age_recipient : String,
    channels : Array(Hotdish::Remote::AgentChannel),
    smtp : Hotdish::Remote::AgentSmtp?,
    deadman : Hotdish::Remote::AgentDeadMan?,
    rules : Array(Hotdish::Remote::AgentRule),
    hosts : Array(Hotdish::Remote::AgentHostRef),
    window_start_hour : Int32,
    window_end_hour : Int32,
    synced_at : Int64 = Hotdish::Remote.now do
    include JSON::Serializable
  end

  record Hello,
    version : String,
    host_id : Int64,
    host_name : String,
    last_acked_seq : Int64,
    arch : String = "amd64",
    pending_events : Int64 = 0_i64,
    epoch : String = "",
    protocol : Int32 = Hotdish::Remote::PROTOCOL_VERSION,
    type : String = "hello" do
    include JSON::Serializable
  end
end

def sync_request(heartbeat : Int32, sample : Int32 = 2, id : String = Random::Secure.hex(4)) : LProtocol::Request
  config = Hotdish::Remote::AgentConfig.new([] of Hotdish::Remote::AgentSchedule, nil, "", [] of Hotdish::Remote::AgentChannel, nil, nil, [] of Hotdish::Remote::AgentRule, [] of Hotdish::Remote::AgentHostRef, 1, 6, heartbeat_seconds: heartbeat, sample_seconds: sample)
  LProtocol.request("config_sync", config, id)
end

def await_response(controller : Hotdish::Remote::Transport, id : String) : Nil
  10.times do
    frame = SpecSupport.read_frame(controller)
    return if frame.is_a?(LProtocol::Response) && frame.id == id
  end
  raise "no answer for #{id}"
end

describe "server check-ins" do
  describe "the config push" do
    it "carries the check-in and sample times from settings" do
      host_id = SpecSupport.add_remote_host("rack")
      config = Hotdish::Remote::ConfigBuilder.build(host_id)
      config.heartbeat_seconds.should eq(15)
      config.sample_seconds.should eq(2)
      Hotdish::Settings.set("agent.heartbeat_seconds", "5")
      Hotdish::Settings.set("agent.sample_seconds", "10")
      json = Hotdish::Remote::ConfigBuilder.build(host_id).to_json
      json.should contain(%("heartbeat_seconds":5))
      json.should contain(%("sample_seconds":10))
    end

    it "reaches a connected agent and is pushed again when the timing changes" do
      Hotdish::Settings.set("agent.heartbeat_seconds", "20")
      rig = LoopRig.new
      rig.start
      rig.settle
      SpecSupport.eventually { rig.agent.client.configs.load.try(&.heartbeat_seconds) == 20 }
      rig.agent.client.receive_timeout.should eq(60.seconds)
      Hotdish::Settings.set("agent.heartbeat_seconds", "4")
      Hotdish::Settings.set("agent.sample_seconds", "6")
      Hotdish::Remote::Controller.apply_checkins(rig.registry)
      SpecSupport.eventually { rig.agent.client.configs.load.try(&.heartbeat_seconds) == 4 }
      rig.agent.client.receive_timeout.should eq(12.seconds)
      rig.agent.client.sample_interval.should eq(6.seconds)
    end
  end

  describe "the agent" do
    it "waits generously until the panel says how often it checks in, then follows each new value" do
      rig = SpecSupport::AgentRig.new
      controller = rig.connect
      SpecSupport.read_frame(controller).as(LProtocol::Hello).checkins.should be_true
      rig.client.receive_timeout.should eq(360.seconds)
      rig.client.sample_interval.should eq(2.seconds)
      request = sync_request(30, 10)
      controller.send(request)
      await_response(controller, request.id)
      rig.client.receive_timeout.should eq(90.seconds)
      rig.client.sample_interval.should eq(10.seconds)
      request = sync_request(500, 0)
      controller.send(request)
      await_response(controller, request.id)
      rig.client.receive_timeout.should eq(360.seconds)
      rig.client.sample_interval.should eq(2.seconds)
    end

    it "drops a quiet panel after 3 missed check-ins at the new time, without reconnecting first" do
      rig = SpecSupport::AgentRig.new
      controller = rig.connect
      SpecSupport.read_frame(controller)
      request = sync_request(2)
      controller.send(request)
      await_response(controller, request.id)
      started = Time.instant
      SpecSupport.eventually(10.seconds) { controller.closed? || !rig.client.connected? }
      (Time.instant - started).should be >= 5.seconds
    end

    it "starts over with the generous wait on every new connection" do
      rig = SpecSupport::AgentRig.new
      controller = rig.connect
      SpecSupport.read_frame(controller)
      request = sync_request(2)
      controller.send(request)
      await_response(controller, request.id)
      rig.client.receive_timeout.should eq(6.seconds)
      controller.close
      SpecSupport.eventually { !rig.client.connected? }
      again = rig.connect
      SpecSupport.read_frame(again)
      rig.client.receive_timeout.should eq(360.seconds)
    end
  end

  describe "old agents" do
    it "read a config with the new keys and keep their own timing" do
      config = Hotdish::Remote::AgentConfig.new([] of Hotdish::Remote::AgentSchedule, nil, "age1abc", [] of Hotdish::Remote::AgentChannel, nil, Hotdish::Remote::AgentDeadMan.new("", 60), [] of Hotdish::Remote::AgentRule, [Hotdish::Remote::AgentHostRef.new(2_i64, "rack")], 1, 6, heartbeat_seconds: 5, sample_seconds: 30)
      old = OldAgent::Config.from_json(config.to_json)
      old.age_recipient.should eq("age1abc")
      old.hosts.first.name.should eq("rack")
      old.window_end_hour.should eq(6)
    end

    it "read a new hello as an old panel would, and an old hello reads as not following check-ins" do
      hello = LProtocol::Hello.new(Hotdish::VERSION, 2_i64, "rack", 0_i64, checkins: true)
      OldAgent::Hello.from_json(hello.to_json).host_name.should eq("rack")
      old = OldAgent::Hello.new("0.1.20", 2_i64, "rack", 0_i64)
      LProtocol.parse(old.to_json).as(LProtocol::Hello).checkins.should be_false
    end

    it "parse a config from an old panel with the built-in timing" do
      json = OldAgent::Config.new([] of Hotdish::Remote::AgentSchedule, nil, "", [] of Hotdish::Remote::AgentChannel, nil, nil, [] of Hotdish::Remote::AgentRule, [] of Hotdish::Remote::AgentHostRef, 1, 6).to_json
      config = Hotdish::Remote::AgentConfig.from_json(json)
      config.heartbeat_seconds.should eq(15)
      config.sample_seconds.should eq(2)
      config.heartbeat.should eq(15.seconds)
    end

    it "keep getting pinged at least every 15 seconds, since they give up after 45" do
      Hotdish::Settings.set("agent.heartbeat_seconds", "60")
      host_id = SpecSupport.add_remote_host("old")
      registry = Hotdish::Remote::SessionRegistry.new
      controller, agent_side = Hotdish::Remote::MemoryTransport.pair
      remote = registry.remote_for(host_id, "old")
      session = Hotdish::Remote::Session.new(host_id, "old", controller, remote, Hotdish::Remote::Liveness.new, registry)
      spawn { session.run }
      agent_side.send(OldAgent::Hello.new(Hotdish::VERSION, host_id, "old", 0_i64).to_json)
      SpecSupport.eventually { registry.get?(host_id) }
      session.follows_checkins?.should be_false
      session.heartbeat_interval.should eq(15.seconds)
      Hotdish::Settings.set("agent.heartbeat_seconds", "5")
      session.heartbeat_interval.should eq(5.seconds)
      controller.close
    end
  end

  describe "the panel" do
    it "pings at the configured time for agents that follow it" do
      Hotdish::Settings.set("agent.heartbeat_seconds", "60")
      rig = LoopRig.new
      rig.start
      rig.settle
      session = rig.session.not_nil!
      session.follows_checkins?.should be_true
      session.heartbeat_interval.should eq(60.seconds)
    end

    it "pings right away when the timing changes instead of finishing the old wait" do
      Hotdish::Settings.set("agent.heartbeat_seconds", "120")
      rig = LoopRig.new
      rig.start
      rig.settle
      Hotdish.db.writer.exec("UPDATE hosts SET last_seen_at = 0 WHERE id = ?", rig.host_id)
      Hotdish::Settings.set("agent.heartbeat_seconds", "2")
      Hotdish::Remote::Controller.apply_checkins(rig.registry)
      SpecSupport.eventually { Hotdish.db.reader.query_one("SELECT last_seen_at FROM hosts WHERE id = ?", rig.host_id, as: Int64) > 0 }
    end

    it "marks a host offline after 3 missed check-ins and alerts at the host offline threshold" do
      Hotdish::Settings.set("agent.heartbeat_seconds", "4")
      Hotdish.db.writer.exec("UPDATE alert_rules SET threshold = 30 WHERE key = 'host_offline'")
      now = 0_i64
      liveness = Hotdish::Remote::Liveness.new(-> { now })
      events = [] of String
      liveness.on_offline = ->(id : Int64) { events << "offline"; nil }
      liveness.on_alert = ->(id : Int64) { events << "alert"; nil }
      liveness.seen(1_i64)
      now = 11_i64
      liveness.tick
      events.should be_empty
      now = 12_i64
      liveness.tick
      events.should eq(["offline"])
      now = 29_i64
      liveness.tick
      events.should eq(["offline"])
      now = 30_i64
      liveness.tick
      events.should eq(["offline", "alert"])
    end

    it "never alerts before the host is offline, even with a short threshold" do
      Hotdish::Settings.set("agent.heartbeat_seconds", "60")
      Hotdish.db.writer.exec("UPDATE alert_rules SET threshold = 30 WHERE key = 'host_offline'")
      now = 0_i64
      liveness = Hotdish::Remote::Liveness.new(-> { now })
      events = [] of String
      liveness.on_offline = ->(id : Int64) { events << "offline"; nil }
      liveness.on_alert = ->(id : Int64) { events << "alert"; nil }
      liveness.seen(1_i64)
      now = 179_i64
      liveness.tick
      events.should be_empty
      now = 180_i64
      liveness.tick
      events.should eq(["offline", "alert"])
    end

    it "keeps the old, longer limit for a while after the check-in time drops" do
      Hotdish::Settings.set("agent.heartbeat_seconds", "2")
      Hotdish::Checkins.dead_after.should eq(6)
      Hotdish::Checkins.changed(60, 1000_i64)
      Hotdish::Checkins.dead_after(1000_i64).should eq(180)
      Hotdish::Checkins.dead_after(1179_i64).should eq(180)
      Hotdish::Checkins.dead_after(1180_i64).should eq(6)
      Hotdish::Checkins.changed(1, 2000_i64)
      Hotdish::Checkins.dead_after(2000_i64).should eq(6)
    end

    it "says how long the host was quiet in the alert" do
      Hotdish.db.writer.exec("UPDATE alert_rules SET threshold = 300 WHERE key = 'host_offline'")
      host_id = SpecSupport.add_remote_host("rack", nil, "online")
      Hotdish::Remote::Controller.raise_offline_alert(host_id, Hotdish::Remote::Liveness.new)
      Hotdish::Monitoring::Alerts.firing_for("host_offline").first.message.should eq("rack hasn't checked in for 5 minutes.")
    end

    it "lets the remote stats cache cover a slower sample time" do
      Hotdish::Remote::RemoteHost.stats_fresh.should eq(10)
      Hotdish::Settings.set("agent.sample_seconds", "30")
      Hotdish::Remote::RemoteHost.stats_fresh.should eq(60)
    end
  end
end
