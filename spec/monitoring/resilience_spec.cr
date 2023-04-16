require "./support/helpers"

private def firing_subjects(rule_key : String) : Array(String)
  Hotdish::Monitoring::Alerts.firing_for(rule_key).map(&.subject).sort
end

private def disk(percent : Int64) : Array(Hotdish::HostTypes::DiskUsage)
  [Hotdish::HostTypes::DiskUsage.new("/", "/dev/sda1", 100_i64, percent)]
end

describe "monitoring resilience" do
  clock = MonitoringSpec::TestClock.new
  sink = MonitoringSpec::Sink.new
  host = MonitoringSpec::StubHost.new

  before_each do
    clock = MonitoringSpec::TestClock.new
    sink = MonitoringSpec::Sink.new
    MonitoringSpec.reset(clock, sink)
    host = MonitoringSpec::StubHost.new
    Hotdish::Hosts.register(host)
    Hotdish::Monitoring::Sampler.stats_timeout = 5.seconds
    Hotdish::Monitoring::Sampler.agent_timeout = 5.seconds
  end

  describe "hung calls" do
    it "never starts a second stats call while one is still hanging" do
      Hotdish::Monitoring::Sampler.stats_timeout = 50.milliseconds
      host.hang_stats = true
      3.times { Hotdish::Monitoring::Sampler.sample(host, clock.now) }
      host.stats_calls.should eq 1
      Hotdish::Monitoring.in_flight?("host_stats:1").should be_true
      Hotdish::Monitoring.in_flight?("domain_stats:1").should be_true
    end

    it "never starts a second ping for the same vm while one is hanging" do
      Hotdish::Monitoring::Sampler.agent_timeout = 50.milliseconds
      MonitoringSpec.insert_vm("web01")
      host.domains = [MonitoringSpec.domain_stats("web01")]
      Hotdish::Monitoring::Sampler.sample(host, clock.now)
      host.hang_ping = true
      3.times { Hotdish::Monitoring::Sampler.check_agents(host, clock.now) }
      host.ping_calls.should eq ["web01"]
      Hotdish::Monitoring.store.agent_bad_since(1_i64, "web01").should eq clock.now
    end

    it "clears the in-flight mark when the call finishes" do
      host.domains = [MonitoringSpec.domain_stats("web01")]
      Hotdish::Monitoring::Sampler.sample(host, clock.now)
      Fiber.yield
      Hotdish::Monitoring.in_flight?("host_stats:1").should be_false
      Hotdish::Monitoring::Sampler.sample(host, clock.now + 2)
      host.stats_calls.should eq 2
    end

    it "does not check agents before the first domain sample" do
      MonitoringSpec.insert_vm("web01")
      Hotdish::Monitoring::Sampler.check_agents(host, clock.now)
      host.ping_calls.should be_empty
    end
  end

  describe "non-finite values" do
    it "records and publishes nothing for a sample with NaN or infinity" do
      subscription = Hotdish::Events.hub.subscribe
      Hotdish::Events.hub.listen(subscription, "host:1")
      Hotdish::Events.hub.listen(subscription, "vm:web01")
      host.stats = MonitoringSpec.host_stats(cpu: Float64::NAN)
      host.domains = [MonitoringSpec.domain_stats("web01", cpu: Float64::INFINITY)]
      Hotdish::Monitoring::Sampler.sample(host, clock.now)
      Hotdish::Monitoring.latest_host(1_i64).should be_nil
      Hotdish::Monitoring.latest_vm("web01").should be_nil
      Hotdish::Monitoring.store.keys.should be_empty
      select
      when subscription.channel.receive
        fail "published a non-finite sample"
      else
      end
      Hotdish::Events.hub.unsubscribe(subscription)
    end
  end

  describe "flapping" do
    before_each { Hotdish::Monitoring::Engine.clear_after = 3 }

    it "resolves only after three clear evaluations in a row" do
      host.stats = MonitoringSpec.host_stats(disks: disk(90_i64))
      Hotdish::Monitoring::Sampler.sample(host, clock.now)
      Hotdish::Monitoring::Engine.run
      firing_subjects("host_disk").size.should eq 1
      host.stats = MonitoringSpec.host_stats(disks: disk(50_i64))
      2.times do
        clock.advance(30)
        Hotdish::Monitoring::Sampler.sample(host, clock.now)
        Hotdish::Monitoring::Engine.run
      end
      firing_subjects("host_disk").size.should eq 1
      host.stats = MonitoringSpec.host_stats(disks: disk(90_i64))
      clock.advance(30)
      Hotdish::Monitoring::Sampler.sample(host, clock.now)
      Hotdish::Monitoring::Engine.run
      host.stats = MonitoringSpec.host_stats(disks: disk(50_i64))
      2.times do
        clock.advance(30)
        Hotdish::Monitoring::Sampler.sample(host, clock.now)
        Hotdish::Monitoring::Engine.run
      end
      firing_subjects("host_disk").size.should eq 1
      clock.advance(30)
      Hotdish::Monitoring::Sampler.sample(host, clock.now)
      Hotdish::Monitoring::Engine.run
      firing_subjects("host_disk").should be_empty
      sink.kinds.should eq ["firing", "resolved"]
    end

    it "keeps a percentage alert while the value is within two points of the threshold" do
      host.stats = MonitoringSpec.host_stats(disks: disk(90_i64))
      Hotdish::Monitoring::Sampler.sample(host, clock.now)
      Hotdish::Monitoring::Engine.run
      host.stats = MonitoringSpec.host_stats(disks: disk(84_i64))
      6.times do
        clock.advance(30)
        Hotdish::Monitoring::Sampler.sample(host, clock.now)
        Hotdish::Monitoring::Engine.run
      end
      firing_subjects("host_disk").size.should eq 1
      host.stats = MonitoringSpec.host_stats(disks: disk(82_i64))
      3.times do
        clock.advance(30)
        Hotdish::Monitoring::Sampler.sample(host, clock.now)
        Hotdish::Monitoring::Engine.run
      end
      firing_subjects("host_disk").should be_empty
    end

    it "applies the same band to ram" do
      MonitoringSpec.set_rule("host_ram", duration: 0)
      host.stats = MonitoringSpec.host_stats(memory_used_kb: 9_500_000_i64)
      Hotdish::Monitoring::Sampler.sample(host, clock.now)
      Hotdish::Monitoring::Engine.run
      host.stats = MonitoringSpec.host_stats(memory_used_kb: 8_900_000_i64)
      5.times do
        clock.advance(30)
        Hotdish::Monitoring::Sampler.sample(host, clock.now)
        Hotdish::Monitoring::Engine.run
      end
      firing_subjects("host_ram").size.should eq 1
    end

    it "uses the clear streak for libvirtd and mdraid too" do
      host.stats = MonitoringSpec.host_stats(libvirtd_up: false, raid: [Hotdish::HostTypes::RaidArray.new("md0", "degraded", true)])
      Hotdish::Monitoring::Sampler.sample(host, clock.now)
      Hotdish::Monitoring::Engine.run
      host.stats = MonitoringSpec.host_stats
      2.times do
        clock.advance(30)
        Hotdish::Monitoring::Sampler.sample(host, clock.now)
        Hotdish::Monitoring::Engine.run
      end
      firing_subjects("libvirtd_down").size.should eq 1
      firing_subjects("mdraid_degraded").size.should eq 1
      clock.advance(30)
      Hotdish::Monitoring::Sampler.sample(host, clock.now)
      Hotdish::Monitoring::Engine.run
      firing_subjects("libvirtd_down").should be_empty
      firing_subjects("mdraid_degraded").should be_empty
    end
  end

  describe "restart" do
    it "keeps agent and vm alerts until the new process has observed the vm" do
      MonitoringSpec.insert_vm("web01")
      Hotdish::Monitoring::Alerts.fire("agent_unresponsive", "vm:web01", "silent", 1_i64)
      Hotdish::Monitoring::Alerts.fire("vm_stopped", "vm:web01", "down", 1_i64)
      Hotdish::Monitoring.store.clear
      Hotdish::Monitoring.store.record_host(1_i64, MonitoringSpec.host_stats, clock.now)
      Hotdish::Monitoring::Engine.run
      firing_subjects("agent_unresponsive").should eq ["vm:web01"]
      firing_subjects("vm_stopped").should eq ["vm:web01"]
      host.domains = [MonitoringSpec.domain_stats("web01")]
      Hotdish::Monitoring::Sampler.sample(host, clock.now)
      Hotdish::Monitoring::Engine.run
      firing_subjects("vm_stopped").should be_empty
      firing_subjects("agent_unresponsive").should eq ["vm:web01"]
      Hotdish::Monitoring::Sampler.check_agents(host, clock.now)
      Hotdish::Monitoring::Engine.run
      firing_subjects("agent_unresponsive").should be_empty
    end

    it "resolves an agent alert when the vm is observed down" do
      MonitoringSpec.insert_vm("web01")
      Hotdish::Monitoring::Alerts.fire("agent_unresponsive", "vm:web01", "silent", 1_i64)
      Hotdish::Monitoring.store.clear
      host.domains = [MonitoringSpec.domain_stats("web01", Hotdish::HostTypes::DomainState::ShutOff)]
      Hotdish::Monitoring::Sampler.sample(host, clock.now)
      Hotdish::Monitoring::Engine.run
      firing_subjects("agent_unresponsive").should be_empty
    end

    it "prunes per-vm state for vms that were deleted" do
      MonitoringSpec.insert_vm("web01")
      host.domains = [MonitoringSpec.domain_stats("web01")]
      Hotdish::Monitoring::Sampler.sample(host, clock.now)
      Hotdish::Monitoring.store.observe_agent(1_i64, "web01", true, clock.now)
      Hotdish::Monitoring.store.set_tailscale("web01", true)
      Hotdish.db.writer.exec("DELETE FROM vms")
      host.domains = [] of Hotdish::HostTypes::DomainStats
      Hotdish::Monitoring::Sampler.sample(host, clock.now + 2)
      Hotdish::Monitoring.store.vm_state(1_i64, "web01").should be_nil
      Hotdish::Monitoring.store.agent_state(1_i64, "web01").should be_nil
      Hotdish::Monitoring::Sampler.apply_tailscale([] of Hotdish::Tailscale::Device)
      Hotdish::Monitoring.store.tailscale("web01").should be_nil
    end
  end

  describe "rollup tick" do
    it "writes minute rows and then hourly rows as time passes" do
      hour = MonitoringSpec::BASE // 3600 * 3600
      minute = hour + 120
      clock.now = minute + 5
      Hotdish::Monitoring::Rollup.tick(clock.to_proc.call)
      [{10, 10.0}, {20, 30.0}].each do |(offset, cpu)|
        host.stats = MonitoringSpec.host_stats(cpu: cpu)
        Hotdish::Monitoring::Sampler.sample(host, minute + offset)
      end
      clock.now = minute + 65
      Hotdish::Monitoring::Rollup.tick(clock.to_proc.call)
      row = Hotdish.db.reader.query_one("SELECT avg, max FROM metrics_1m WHERE subject = 'host' AND metric = 'cpu' AND ts = ?", minute, as: {Float64, Float64})
      row.should eq({20.0, 30.0})
      Hotdish.db.reader.query_one("SELECT COUNT(*) FROM metrics_1h", as: Int64).should eq 0
      clock.now = hour + 3600 + 30
      Hotdish::Monitoring::Rollup.tick(clock.to_proc.call)
      hourly = Hotdish.db.reader.query_one("SELECT ts, avg, max FROM metrics_1h WHERE subject = 'host' AND metric = 'cpu'", as: {Int64, Float64, Float64})
      hourly.should eq({hour, 20.0, 30.0})
      Hotdish::Monitoring::Rollup.tick(clock.to_proc.call).should be_nil
    end
  end
end
