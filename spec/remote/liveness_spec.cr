require "./remote_helper"

describe Hotdish::Remote::Liveness do
  it "goes offline at 45 seconds, alerts at 2 minutes and resolves on reconnect" do
    now = 1000_i64
    liveness = Hotdish::Remote::Liveness.new(-> { now })
    events = [] of String
    liveness.on_online = ->(id : Int64) { events << "online #{id}"; nil }
    liveness.on_offline = ->(id : Int64) { events << "offline #{id}"; nil }
    liveness.on_alert = ->(id : Int64) { events << "alert #{id}"; nil }
    liveness.on_resolve = ->(id : Int64) { events << "resolve #{id}"; nil }
    liveness.seen(7_i64)
    events.should eq(["online 7"])
    now = 1044_i64
    liveness.tick
    events.size.should eq(1)
    now = 1045_i64
    liveness.tick
    events.last.should eq("offline 7")
    liveness.state(7_i64).should eq(Hotdish::Remote::Liveness::State::Offline)
    now = 1119_i64
    liveness.tick
    events.size.should eq(2)
    now = 1120_i64
    liveness.tick
    events.last.should eq("alert 7")
    liveness.state(7_i64).should eq(Hotdish::Remote::Liveness::State::Alerted)
    now = 1500_i64
    liveness.tick
    events.count("alert 7").should eq(1)
    liveness.seen(7_i64)
    events.last(2).should eq(["online 7", "resolve 7"])
    liveness.state(7_i64).should eq(Hotdish::Remote::Liveness::State::Online)
  end

  it "does not alert when the agent comes back before two minutes" do
    now = 0_i64
    liveness = Hotdish::Remote::Liveness.new(-> { now })
    events = [] of String
    liveness.on_offline = ->(id : Int64) { events << "offline"; nil }
    liveness.on_alert = ->(id : Int64) { events << "alert"; nil }
    liveness.on_resolve = ->(id : Int64) { events << "resolve"; nil }
    liveness.seen(1_i64)
    now = 60_i64
    liveness.tick
    liveness.seen(1_i64)
    now = 300_i64
    liveness.tick
    events.should eq(["offline", "offline", "alert"])
  end

  it "tracks hosts that never connected" do
    now = 0_i64
    liveness = Hotdish::Remote::Liveness.new(-> { now })
    alerts = [] of Int64
    liveness.on_alert = ->(id : Int64) { alerts << id; nil }
    liveness.track(4_i64)
    now = 121_i64
    liveness.tick
    alerts.should eq([4_i64])
    liveness.forget(4_i64)
    now = 500_i64
    liveness.tick
    alerts.size.should eq(1)
  end

  it "wires offline, alert and resolve to hosts, the registry and monitoring alerts" do
    host_id = SpecSupport.add_remote_host("rack", nil, "online")
    now = 0_i64
    liveness = Hotdish::Remote::Liveness.new(-> { now })
    Hotdish::Remote::Controller.wire(liveness)
    Hotdish::Hosts.register(Hotdish::Remote::RemoteHost.new(host_id, "rack"))
    liveness.seen(host_id)
    now = 50_i64
    liveness.tick
    Hotdish.db.reader.query_one("SELECT status FROM hosts WHERE id = ?", host_id, as: String).should eq("offline")
    Hotdish::Hosts.get?(host_id).should be_nil
    now = 130_i64
    liveness.tick
    alert = Hotdish::Monitoring::Alerts.firing_for("host_offline").first
    alert.subject.should eq("host:rack")
    alert.host_id.should eq(host_id)
    liveness.seen(host_id)
    Hotdish::Monitoring::Alerts.firing_for("host_offline").should be_empty
    Hotdish::Monitoring::Alerts.find(alert.id).not_nil!.status.should eq("resolved")
  end

  it "counts a tracked host as reconnecting until it connects or its grace runs out" do
    now = 0_i64
    liveness = Hotdish::Remote::Liveness.new(-> { now })
    registry = Hotdish::Remote::SessionRegistry.new
    Hotdish::Remote::Controller.reconnecting?(9_i64, liveness, registry).should be_false
    liveness.track(9_i64)
    Hotdish::Remote::Controller.reconnecting?(9_i64, liveness, registry).should be_true
    now = 45_i64
    liveness.tick
    Hotdish::Remote::Controller.reconnecting?(9_i64, liveness, registry).should be_false
  end
end
