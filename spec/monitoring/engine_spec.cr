require "./support/helpers"

private def firing_subjects(rule_key : String) : Array(String)
  Hotdish::Monitoring::Alerts.firing_for(rule_key).map(&.subject).sort!
end

private def sample(host : MonitoringSpec::StubHost, clock : MonitoringSpec::TestClock) : Nil
  Hotdish::Monitoring::Sampler.sample(host, clock.now)
end

describe Hotdish::Monitoring::Engine do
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

  describe "host_disk" do
    it "fires for each mount over the threshold and resolves when it drops" do
      host.stats = MonitoringSpec.host_stats(disks: [
        Hotdish::HostTypes::DiskUsage.new("/", "/dev/sda1", 100_i64, 90_i64),
        Hotdish::HostTypes::DiskUsage.new("/var", "/dev/sdb1", 100_i64, 86_i64),
        Hotdish::HostTypes::DiskUsage.new("/data", "/dev/sdc1", 100_i64, 85_i64),
      ])
      sample(host, clock)
      Hotdish::Monitoring::Engine.run
      firing_subjects("host_disk").should eq ["host:local:/", "host:local:/var"]
      Hotdish::Monitoring::Alerts.firing_for("host_disk").find! { |alert| alert.subject == "host:local:/var" }.message.should eq "/var on local is 86% full (limit 85%)"
      clock.advance(30)
      host.stats = MonitoringSpec.host_stats(disks: [Hotdish::HostTypes::DiskUsage.new("/", "/dev/sda1", 100_i64, 50_i64)])
      sample(host, clock)
      Hotdish::Monitoring::Engine.run
      firing_subjects("host_disk").should be_empty
      sink.kinds.should eq ["firing", "firing", "resolved", "resolved"]
    end

    it "honors an edited threshold" do
      MonitoringSpec.set_rule("host_disk", threshold: 95.0)
      host.stats = MonitoringSpec.host_stats(disks: [Hotdish::HostTypes::DiskUsage.new("/", "/dev/sda1", 100_i64, 90_i64)])
      sample(host, clock)
      Hotdish::Monitoring::Engine.run
      firing_subjects("host_disk").should be_empty
    end

    it "leaves alerts alone when the host stopped reporting" do
      host.stats = MonitoringSpec.host_stats(disks: [Hotdish::HostTypes::DiskUsage.new("/", "/dev/sda1", 100_i64, 90_i64)])
      sample(host, clock)
      Hotdish::Monitoring::Engine.run
      clock.advance(600)
      Hotdish::Monitoring::Engine.run
      firing_subjects("host_disk").should eq ["host:local:/"]
    end

    it "clears alerts only for hosts with a fresh sample" do
      Hotdish.db.writer.exec("INSERT INTO hosts (id, name, kind, status) VALUES (2, 'rack2', 'remote', 'online')")
      remote = MonitoringSpec::StubHost.new(2_i64, "rack2")
      Hotdish::Hosts.register(remote)
      Hotdish::Monitoring::Alerts.fire("host_disk", "host:local:/", "full", host.id)
      Hotdish::Monitoring::Alerts.fire("host_disk", "host:rack2:/", "full", remote.id)
      sample(remote, clock)
      clock.advance(Hotdish::Monitoring::Engine.fresh_seconds + 1)
      sample(host, clock)
      Hotdish::Monitoring::Engine.run
      firing_subjects("host_disk").should eq ["host:rack2:/"]
      sample(remote, clock)
      Hotdish::Monitoring::Engine.run
      firing_subjects("host_disk").should be_empty
    end

    it "starts the clear count over when the rule is disabled and re-enabled" do
      Hotdish::Monitoring::Engine.clear_after = 2
      sample(host, clock)
      Hotdish::Monitoring::Alerts.fire("host_disk", "host:local:/", "full", host.id)
      Hotdish::Monitoring::Engine.run
      firing_subjects("host_disk").size.should eq 1
      MonitoringSpec.set_rule("host_disk", enabled: false)
      Hotdish::Monitoring::Engine.run
      firing_subjects("host_disk").should be_empty
      MonitoringSpec.set_rule("host_disk")
      Hotdish::Monitoring::Alerts.fire("host_disk", "host:local:/", "full again", host.id)
      Hotdish::Monitoring::Engine.run
      firing_subjects("host_disk").size.should eq 1
      Hotdish::Monitoring::Engine.run
      firing_subjects("host_disk").should be_empty
    end

    it "resolves alerts and stops evaluating when the rule is disabled" do
      host.stats = MonitoringSpec.host_stats(disks: [Hotdish::HostTypes::DiskUsage.new("/", "/dev/sda1", 100_i64, 90_i64)])
      sample(host, clock)
      Hotdish::Monitoring::Engine.run
      firing_subjects("host_disk").size.should eq 1
      MonitoringSpec.set_rule("host_disk", enabled: false)
      Hotdish::Monitoring::Engine.run
      firing_subjects("host_disk").should be_empty
    end
  end

  describe "host_ram" do
    it "only fires after memory has stayed over the threshold for the duration" do
      host.stats = MonitoringSpec.host_stats(memory_used_kb: 9_500_000_i64)
      start = clock.now
      (0..150).each do |step|
        Hotdish::Monitoring::Sampler.sample(host, start + step * 2)
      end
      clock.now = start + 300
      Hotdish::Monitoring::Engine.run
      firing_subjects("host_ram").should eq ["host:local"]
      Hotdish::Monitoring::Alerts.firing_for("host_ram")[0].message.should eq "RAM on local is 95% used, over the 90% limit for 5m"
    end

    it "does not fire while the rise is younger than the duration" do
      host.stats = MonitoringSpec.host_stats(memory_used_kb: 9_500_000_i64)
      start = clock.now
      (0..100).each { |step| Hotdish::Monitoring::Sampler.sample(host, start + step * 2) }
      clock.now = start + 200
      Hotdish::Monitoring::Engine.run
      firing_subjects("host_ram").should be_empty
    end

    it "does not fire when a dip interrupted the high period" do
      start = clock.now
      (0..150).each do |step|
        used = step == 50 ? 5_000_000_i64 : 9_500_000_i64
        host.stats = MonitoringSpec.host_stats(memory_used_kb: used)
        Hotdish::Monitoring::Sampler.sample(host, start + step * 2)
      end
      clock.now = start + 300
      Hotdish::Monitoring::Engine.run
      firing_subjects("host_ram").should be_empty
    end

    it "stays firing while still high and resolves when it falls" do
      host.stats = MonitoringSpec.host_stats(memory_used_kb: 9_500_000_i64)
      start = clock.now
      (0..150).each { |step| Hotdish::Monitoring::Sampler.sample(host, start + step * 2) }
      clock.now = start + 300
      Hotdish::Monitoring::Engine.run
      clock.now = start + 330
      host.stats = MonitoringSpec.host_stats(memory_used_kb: 9_500_000_i64)
      Hotdish::Monitoring::Sampler.sample(host, clock.now)
      Hotdish::Monitoring::Engine.run
      firing_subjects("host_ram").size.should eq 1
      sink.kinds.should eq ["firing"]
      clock.now = start + 360
      host.stats = MonitoringSpec.host_stats(memory_used_kb: 2_000_000_i64)
      Hotdish::Monitoring::Sampler.sample(host, clock.now)
      Hotdish::Monitoring::Engine.run
      firing_subjects("host_ram").should be_empty
      sink.kinds.should eq ["firing", "resolved"]
    end

    it "fires immediately with a zero duration" do
      MonitoringSpec.set_rule("host_ram", duration: 0)
      host.stats = MonitoringSpec.host_stats(memory_used_kb: 9_500_000_i64)
      sample(host, clock)
      Hotdish::Monitoring::Engine.run
      firing_subjects("host_ram").should eq ["host:local"]
    end
  end

  describe "smart_failure" do
    it "fires for unhealthy devices, reading only the cache the refresher fills hourly" do
      host.smart_reports = [
        Hotdish::HostTypes::SmartReport.new("/dev/sda", true, "PASSED"),
        Hotdish::HostTypes::SmartReport.new("/dev/sdb", false, "FAILED"),
      ]
      Hotdish::Monitoring::Engine.run
      host.smart_calls.should eq 0
      firing_subjects("smart_failure").should be_empty
      Hotdish::Monitoring::Engine.refresh_smart(host, clock.now)
      Hotdish::Monitoring::Engine.run
      firing_subjects("smart_failure").should eq ["host:local:/dev/sdb"]
      clock.advance(1800)
      Hotdish::Monitoring::Engine.refresh_smart(host, clock.now)
      host.smart_calls.should eq 1
      clock.advance(1800)
      host.smart_reports = [Hotdish::HostTypes::SmartReport.new("/dev/sdb", true, "PASSED")]
      Hotdish::Monitoring::Engine.refresh_smart(host, clock.now)
      host.smart_calls.should eq 2
      Hotdish::Monitoring::Engine.run
      firing_subjects("smart_failure").should be_empty
    end
  end

  describe "vm_stopped" do
    it "fires only after the vm has been down for the rule duration" do
      MonitoringSpec.insert_vm("web01")
      MonitoringSpec.insert_vm("stopped01", desired: "stopped")
      host.domains = [
        MonitoringSpec.domain_stats("web01", Hotdish::HostTypes::DomainState::ShutOff),
        MonitoringSpec.domain_stats("stopped01", Hotdish::HostTypes::DomainState::ShutOff),
      ]
      sample(host, clock)
      Hotdish::Monitoring::Engine.run
      firing_subjects("vm_stopped").should be_empty
      clock.advance(30)
      sample(host, clock)
      Hotdish::Monitoring::Engine.run
      firing_subjects("vm_stopped").should be_empty
      clock.advance(30)
      sample(host, clock)
      Hotdish::Monitoring::Engine.run
      firing_subjects("vm_stopped").should eq ["vm:web01"]
      Hotdish::Monitoring::Alerts.firing_for("vm_stopped")[0].message.should eq "web01 should be running but has been down for 1m"
    end

    it "resolves when the vm comes back" do
      MonitoringSpec.insert_vm("web01")
      host.domains = [MonitoringSpec.domain_stats("web01", Hotdish::HostTypes::DomainState::Crashed)]
      sample(host, clock)
      clock.advance(90)
      sample(host, clock)
      Hotdish::Monitoring::Engine.run
      firing_subjects("vm_stopped").size.should eq 1
      clock.advance(10)
      host.domains = [MonitoringSpec.domain_stats("web01")]
      sample(host, clock)
      Hotdish::Monitoring::Engine.run
      firing_subjects("vm_stopped").should be_empty
    end

    it "ignores vms that are still provisioning" do
      MonitoringSpec.insert_vm("new01", status: "provisioning")
      host.domains = [] of Hotdish::HostTypes::DomainStats
      sample(host, clock)
      clock.advance(300)
      sample(host, clock)
      Hotdish::Monitoring::Engine.run
      firing_subjects("vm_stopped").should be_empty
    end

    it "counts a vm missing from the domain list as down" do
      MonitoringSpec.insert_vm("web01")
      host.domains = [] of Hotdish::HostTypes::DomainStats
      sample(host, clock)
      clock.advance(120)
      sample(host, clock)
      Hotdish::Monitoring::Engine.run
      firing_subjects("vm_stopped").should eq ["vm:web01"]
    end
  end

  describe "vm_disk" do
    it "fires for a filesystem inside a vm over the limit and resolves when it's cleaned up" do
      MonitoringSpec.insert_vm("web01")
      host.domains = [MonitoringSpec.domain_stats("web01")]
      gb = 1024_i64 * 1024 * 1024
      host.filesystems["web01"] = [
        Hotdish::HostTypes::GuestFilesystem.new("/", "ext4", 20_i64 * gb, 19_i64 * gb),
        Hotdish::HostTypes::GuestFilesystem.new("/boot", "ext4", gb, gb // 10),
      ]
      sample(host, clock)
      Hotdish::Monitoring::Sampler.check_agents(host, clock.now)
      Hotdish::Monitoring::Engine.run
      firing_subjects("vm_disk").should eq ["vm:web01:/"]
      Hotdish::Monitoring::Alerts.firing_for("vm_disk").first.message.should eq "/ inside web01 is 95% full, 1 GB left (limit 90%)"
      host.filesystems["web01"] = [Hotdish::HostTypes::GuestFilesystem.new("/", "ext4", 20_i64 * gb, 10_i64 * gb)]
      3.times do
        clock.advance(60)
        sample(host, clock)
        Hotdish::Monitoring::Sampler.check_agents(host, clock.now)
        Hotdish::Monitoring::Engine.run
      end
      firing_subjects("vm_disk").should be_empty
    end

    it "holds a firing alert while the agent stops answering instead of resolving it" do
      MonitoringSpec.insert_vm("web01")
      host.domains = [MonitoringSpec.domain_stats("web01")]
      host.filesystems["web01"] = [Hotdish::HostTypes::GuestFilesystem.new("/", "ext4", 100_i64, 95_i64)]
      sample(host, clock)
      Hotdish::Monitoring::Sampler.check_agents(host, clock.now)
      Hotdish::Monitoring::Engine.run
      host.pings["web01"] = false
      5.times do
        clock.advance(120)
        sample(host, clock)
        Hotdish::Monitoring::Sampler.check_agents(host, clock.now)
        Hotdish::Monitoring::Engine.run
      end
      firing_subjects("vm_disk").should eq ["vm:web01:/"]
    end

    it "honors an edited threshold and ignores agents that don't report sizes" do
      MonitoringSpec.set_rule("vm_disk", threshold: 96.0)
      MonitoringSpec.insert_vm("web01")
      MonitoringSpec.insert_vm("old01")
      host.domains = [MonitoringSpec.domain_stats("web01"), MonitoringSpec.domain_stats("old01")]
      host.filesystems["web01"] = [Hotdish::HostTypes::GuestFilesystem.new("/", "ext4", 100_i64, 95_i64)]
      host.filesystems["old01"] = nil
      sample(host, clock)
      Hotdish::Monitoring::Sampler.check_agents(host, clock.now)
      Hotdish::Monitoring::Engine.run
      firing_subjects("vm_disk").should be_empty
      disks = Hotdish::Monitoring.store.guest_disks(host.id, "old01").should_not be_nil
      disks.filesystems.should be_nil
    end

    it "keeps what each vm takes on the host" do
      MonitoringSpec.insert_vm("web01")
      host.domains = [MonitoringSpec.domain_stats("web01")]
      host.disk_usage = [Hotdish::HostTypes::VmDiskUsage.new("web01", 4096_i64)]
      sample(host, clock)
      Hotdish::Monitoring::Sampler.check_agents(host, clock.now)
      Hotdish::Monitoring.store.host_disk(host.id, "web01").try(&.bytes).should eq 4096_i64
      host.disk_usage = [] of Hotdish::HostTypes::VmDiskUsage
      Hotdish::Monitoring::Sampler.check_agents(host, clock.now)
      Hotdish::Monitoring.store.host_disk(host.id, "web01").should be_nil
    end
  end

  describe "agent_unresponsive" do
    it "fires after five minutes without an answer and resolves when it answers" do
      MonitoringSpec.insert_vm("web01")
      host.domains = [MonitoringSpec.domain_stats("web01")]
      host.pings["web01"] = false
      sample(host, clock)
      Hotdish::Monitoring::Sampler.check_agents(host, clock.now)
      clock.advance(240)
      sample(host, clock)
      Hotdish::Monitoring::Sampler.check_agents(host, clock.now)
      Hotdish::Monitoring::Engine.run
      firing_subjects("agent_unresponsive").should be_empty
      clock.advance(61)
      sample(host, clock)
      Hotdish::Monitoring::Sampler.check_agents(host, clock.now)
      Hotdish::Monitoring::Engine.run
      firing_subjects("agent_unresponsive").should eq ["vm:web01"]
      host.pings["web01"] = true
      clock.advance(60)
      sample(host, clock)
      Hotdish::Monitoring::Sampler.check_agents(host, clock.now)
      Hotdish::Monitoring::Engine.run
      firing_subjects("agent_unresponsive").should be_empty
    end

    it "stays quiet for an ISO install until its agent answers once, then watches it" do
      vm_id = MonitoringSpec.insert_vm("inst01")
      Hotdish.db.writer.exec("INSERT INTO vm_iso_installs (vm_id, iso_name, firmware, osinfo) VALUES (?, 'debian.iso', 'uefi', 'linux2022')", vm_id)
      host.domains = [MonitoringSpec.domain_stats("inst01")]
      host.pings["inst01"] = false
      sample(host, clock)
      Hotdish::Monitoring::Sampler.check_agents(host, clock.now)
      clock.advance(600)
      sample(host, clock)
      Hotdish::Monitoring::Sampler.check_agents(host, clock.now)
      Hotdish::Monitoring::Engine.run
      firing_subjects("agent_unresponsive").should be_empty
      host.pings["inst01"] = true
      clock.advance(30)
      sample(host, clock)
      Hotdish::Monitoring::Sampler.check_agents(host, clock.now)
      Hotdish.db.reader.query_one("SELECT agent_seen_at IS NOT NULL FROM vm_iso_installs WHERE vm_id = ?", vm_id, as: Bool).should be_true
      host.pings["inst01"] = false
      sample(host, clock)
      Hotdish::Monitoring::Sampler.check_agents(host, clock.now)
      clock.advance(400)
      sample(host, clock)
      Hotdish::Monitoring::Sampler.check_agents(host, clock.now)
      Hotdish::Monitoring::Engine.run
      firing_subjects("agent_unresponsive").should eq ["vm:inst01"]
    end
  end

  describe "check_failing" do
    it "fires at the consecutive failure threshold and resolves on recovery or deletion" do
      vm_id = MonitoringSpec.insert_vm("web01")
      check = Hotdish::Monitoring::Checks.create(vm_id, "tcp", "10.0.0.5:22", nil, 60, MonitoringSpec.actor)
      Hotdish.db.writer.exec("UPDATE checks SET consecutive_failures = 2, last_error = 'refused' WHERE id = ?", check.id)
      Hotdish::Monitoring::Engine.run
      firing_subjects("check_failing").should be_empty
      Hotdish.db.writer.exec("UPDATE checks SET consecutive_failures = 3 WHERE id = ?", check.id)
      Hotdish::Monitoring::Engine.run
      firing_subjects("check_failing").should eq ["check:#{check.id}"]
      Hotdish::Monitoring::Alerts.firing_for("check_failing")[0].message.should eq "The TCP check on web01 (10.0.0.5:22) has failed 3 times in a row: refused"
      Hotdish.db.writer.exec("UPDATE checks SET consecutive_failures = 0 WHERE id = ?", check.id)
      Hotdish::Monitoring::Engine.run
      firing_subjects("check_failing").should be_empty
      Hotdish.db.writer.exec("UPDATE checks SET consecutive_failures = 5 WHERE id = ?", check.id)
      Hotdish::Monitoring::Engine.run
      firing_subjects("check_failing").size.should eq 1
      Hotdish::Monitoring::Checks.delete(check.id, MonitoringSpec.actor)
      Hotdish::Monitoring::Engine.run
      firing_subjects("check_failing").should be_empty
    end
  end

  describe "ip_pool_low" do
    it "fires when free addresses drop under the threshold for hosts that have a subnet" do
      Hotdish.db.writer.exec("INSERT INTO subnets (host_id, cidr, gateway, dns) VALUES (1, '10.0.0.0/24', '10.0.0.1', '1.1.1.1')")
      MonitoringSpec.pool(1_i64, 2)
      Hotdish::Monitoring::Engine.run
      firing_subjects("ip_pool_low").should be_empty
      MonitoringSpec.pool(1_i64, 1)
      Hotdish::Monitoring::Engine.run
      firing_subjects("ip_pool_low").should eq ["host:local"]
      MonitoringSpec.pool(1_i64, 10)
      Hotdish::Monitoring::Engine.run
      firing_subjects("ip_pool_low").should be_empty
    end

    it "resolves when the subnet goes away" do
      Hotdish.db.writer.exec("INSERT INTO subnets (host_id, cidr, gateway, dns) VALUES (1, '10.0.0.0/24', '10.0.0.1', '1.1.1.1')")
      MonitoringSpec.pool(1_i64, 0)
      Hotdish::Monitoring::Engine.run
      firing_subjects("ip_pool_low").size.should eq 1
      Hotdish.db.writer.exec("DELETE FROM subnets")
      Hotdish::Monitoring::Engine.run
      firing_subjects("ip_pool_low").should be_empty
    end

    it "skips hosts without a subnet" do
      Hotdish::Monitoring::Engine.run
      firing_subjects("ip_pool_low").should be_empty
    end
  end

  describe "libvirtd_down" do
    it "fires while libvirtd is down" do
      host.stats = MonitoringSpec.host_stats(libvirtd_up: false)
      sample(host, clock)
      Hotdish::Monitoring::Engine.run
      firing_subjects("libvirtd_down").should eq ["host:local"]
      host.stats = MonitoringSpec.host_stats(libvirtd_up: true)
      clock.advance(10)
      sample(host, clock)
      Hotdish::Monitoring::Engine.run
      firing_subjects("libvirtd_down").should be_empty
    end
  end

  describe "mdraid_degraded" do
    it "fires per degraded array" do
      host.stats = MonitoringSpec.host_stats(raid: [
        Hotdish::HostTypes::RaidArray.new("md0", "active", false),
        Hotdish::HostTypes::RaidArray.new("md1", "active (degraded)", true),
      ])
      sample(host, clock)
      Hotdish::Monitoring::Engine.run
      firing_subjects("mdraid_degraded").should eq ["host:local:md1"]
    end
  end

  describe "host_offline" do
    it "fires for remote hosts whose heartbeat is older than the threshold" do
      Hotdish.db.writer.exec("INSERT INTO hosts (id, name, kind, status, last_seen_at) VALUES (2, 'rack2', 'remote', 'online', ?)", clock.now - 100)
      Hotdish.db.writer.exec("INSERT INTO hosts (id, name, kind, status, last_seen_at) VALUES (3, 'rack3', 'remote', 'offline', NULL)")
      Hotdish::Monitoring::Engine.run
      firing_subjects("host_offline").should be_empty
      clock.advance(30)
      Hotdish::Monitoring::Engine.run
      firing_subjects("host_offline").should eq ["host:rack2"]
      Hotdish::Monitoring::Alerts.firing_for("host_offline")[0].host_id.should eq 2
      Hotdish.db.writer.exec("UPDATE hosts SET last_seen_at = ? WHERE id = 2", clock.now)
      Hotdish::Monitoring::Engine.run
      firing_subjects("host_offline").should be_empty
    end

    it "never touches the local host" do
      Hotdish.db.writer.exec("UPDATE hosts SET last_seen_at = ? WHERE id = 1", clock.now - 99999)
      Hotdish::Monitoring::Engine.run
      firing_subjects("host_offline").should be_empty
    end
  end

  it "resolves firing alerts of disabled rules owned by other areas" do
    Hotdish::Monitoring::Alerts.fire("backup_failed", "vm:web01", "backup failed")
    MonitoringSpec.set_rule("backup_failed", enabled: false)
    Hotdish::Monitoring::Engine.run
    firing_subjects("backup_failed").should be_empty
  end

  it "leaves alerts raised by other areas alone" do
    Hotdish::Monitoring::Alerts.fire("backup_failed", "vm:web01", "backup failed")
    Hotdish::Monitoring::Alerts.fire("host_drift", "host:local", "drift")
    Hotdish::Monitoring::Engine.run
    firing_subjects("backup_failed").should eq ["vm:web01"]
    firing_subjects("host_drift").should eq ["host:local"]
  end

  it "keeps evaluating other rules when the pool lookup raises" do
    Hotdish.db.writer.exec("INSERT INTO subnets (host_id, cidr, gateway, dns) VALUES (1, '10.0.0.0/24', '10.0.0.1', '1.1.1.1')")
    Hotdish.db.writer.exec("ALTER TABLE ips RENAME TO ips_gone")
    host.stats = MonitoringSpec.host_stats(libvirtd_up: false)
    sample(host, clock)
    Hotdish::Monitoring::Engine.run
    firing_subjects("libvirtd_down").size.should eq 1
    firing_subjects("ip_pool_low").should be_empty
  end

  describe "evaluating at a given time" do
    it "distinguishes rules that cover all hosts from rules with no observed hosts" do
      {"host_offline", "check_failing", "vm_crashed"}.each do |key|
        rule = Hotdish::Monitoring::Rules.find(key).should_not be_nil
        Hotdish::Monitoring::Engine.evaluate(rule, clock.now).scope.should be_nil
      end
      {"host_disk", "smart_failure", "backup_failed"}.each do |key|
        rule = Hotdish::Monitoring::Rules.find(key).should_not be_nil
        Hotdish::Monitoring::Engine.evaluate(rule, clock.now).scope.should eq Set(Int64).new
      end
    end

    it "judges host disks, libvirtd and raid arrays by the time it was given, not the wall clock" do
      host.stats = MonitoringSpec.host_stats(
        disks: [Hotdish::HostTypes::DiskUsage.new("/", "/dev/sda1", 100_i64, 99_i64)],
        libvirtd_up: false,
        raid: [Hotdish::HostTypes::RaidArray.new("md1", "active (degraded)", true)]
      )
      sample(host, clock)
      later = clock.now + 3600
      {"host_disk", "libvirtd_down", "mdraid_degraded"}.each do |key|
        rule = Hotdish::Monitoring::Rules.find(key).should_not be_nil
        Hotdish::Monitoring::Engine.evaluate(rule, clock.now).bad.should_not be_empty
        Hotdish::Monitoring::Engine.evaluate(rule, later).bad.should be_empty
      end
    end
  end
end
