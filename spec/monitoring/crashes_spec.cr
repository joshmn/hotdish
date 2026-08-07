require "./support/helpers"

private def crashed(name : String, at : Int64, kind : String) : Hotdish::HostTypes::DomainStats
  MonitoringSpec.domain_stats(name).copy_with(crash_at: at, crash_kind: kind)
end

describe Hotdish::Monitoring::Crashes do
  clock = MonitoringSpec::TestClock.new
  sink = MonitoringSpec::Sink.new
  host = MonitoringSpec::StubHost.new

  before_each do
    clock = MonitoringSpec::TestClock.new
    sink = MonitoringSpec::Sink.new
    MonitoringSpec.reset(clock, sink)
    host = MonitoringSpec::StubHost.new
    Hotdish::Hosts.register(host)
  end

  it "raises one plain alert when a VM crashes and clears it an hour later" do
    MonitoringSpec.insert_vm("web01")
    at = clock.now - 5
    host.domains = [crashed("web01", at, "panic")]
    Hotdish::Monitoring::Sampler.sample(host, clock.now)
    Hotdish::Monitoring::Engine.run
    alerts = Hotdish::Monitoring::Alerts.firing_for("vm_crashed")
    alerts.size.should eq(1)
    alerts.first.subject.should eq("vm:web01")
    alerts.first.message.should start_with("web01 crashed and was restarted at ")
    alerts.first.host_id.should eq(host.id)
    Hotdish::Monitoring::Sampler.sample(host, clock.now)
    Hotdish::Monitoring::Engine.run
    sink.kinds.should eq(["firing"])
    clock.advance(3700)
    Hotdish::Monitoring::Engine.run
    Hotdish::Monitoring::Alerts.firing_for("vm_crashed").should be_empty
    sink.kinds.should eq(["firing", "resolved"])
  end

  it "says when the watchdog restarted a frozen VM" do
    MonitoringSpec.insert_vm("db-02")
    host.domains = [crashed("db-02", clock.now, "watchdog")]
    Hotdish::Monitoring::Sampler.sample(host, clock.now)
    Hotdish::Monitoring::Engine.run
    Hotdish::Monitoring::Alerts.firing_for("vm_crashed").first.message.should start_with("db-02 stopped responding and its watchdog restarted it at ")
    Hotdish.db.reader.query_one("SELECT last_crash_kind FROM vms WHERE name = 'db-02'", as: String).should eq("watchdog")
  end

  it "ignores an older crash the panel already saw and agents that don't report crashes" do
    MonitoringSpec.insert_vm("web01")
    MonitoringSpec.insert_vm("web02")
    host.domains = [crashed("web01", clock.now, "panic"), MonitoringSpec.domain_stats("web02")]
    Hotdish::Monitoring::Sampler.sample(host, clock.now)
    host.domains = [crashed("web01", clock.now - 100, "watchdog")]
    Hotdish::Monitoring::Sampler.sample(host, clock.now)
    Hotdish.db.reader.query_one("SELECT last_crash_kind FROM vms WHERE name = 'web01'", as: String).should eq("panic")
    Hotdish.db.reader.query_one("SELECT last_crash_at FROM vms WHERE name = 'web02'", as: Int64?).should be_nil
  end

  it "doesn't fire when the rule is off" do
    MonitoringSpec.insert_vm("web01")
    MonitoringSpec.set_rule("vm_crashed", enabled: false)
    host.domains = [crashed("web01", clock.now, "panic")]
    Hotdish::Monitoring::Sampler.sample(host, clock.now)
    Hotdish::Monitoring::Engine.run
    Hotdish::Monitoring::Alerts.firing_for("vm_crashed").should be_empty
  end

  it "only marks VMs on the host that reported them" do
    Hotdish.db.writer.exec("INSERT INTO hosts (id, name, kind, status) VALUES (2, 'rack2', 'remote', 'online')")
    MonitoringSpec.insert_vm("web01", host_id: 2_i64)
    host.domains = [crashed("web01", clock.now, "panic")]
    Hotdish::Monitoring::Sampler.sample(host, clock.now)
    Hotdish.db.reader.query_one("SELECT last_crash_at FROM vms WHERE name = 'web01'", as: Int64?).should be_nil
  end
end
