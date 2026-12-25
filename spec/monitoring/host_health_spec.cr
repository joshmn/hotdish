require "../spec_helper"
require "./support/helpers"
require "../../src/hotdish/monitoring/host_health"

private alias HealthChecks = Hotdish::Monitoring::HostHealth
private alias HealthStore = Hotdish::Monitoring::Store

private def report_drive(now : Int64, healthy : Bool = true) : Nil
  drive = Hotdish::HostTypes::SmartReport.new("/dev/sda", healthy, healthy ? "passed" : "failed")
  Hotdish::Monitoring.store.store_smart(1_i64, HealthStore::SmartCache.new([drive], now + 3600, now))
end

describe Hotdish::Monitoring::HostHealth do
  it "uses only cached readings with running guests, including SMART and available memory" do
    host = MonitoringSpec::StubHost.new
    Hotdish::Hosts.register(host)
    MonitoringSpec.insert_vm("busy")
    now = MonitoringSpec::BASE
    stats = host.stats.copy_with(swap_total_kb: 8192_i64, swap_free_kb: 4096_i64, hardware_corrupted_kb: 0_i64)
    Hotdish::Monitoring.store.record_host(host.id, stats, now)
    report_drive(now)
    runner = Hotdish::Shell.runner.as(SpecSupport::FakeRunner)
    before = runner.calls.size
    report = HealthChecks.check(host.id, Hotdish::Audit::Actor.new("josh"), now)
    report.status.should eq("passed")
    report.ram_percent.should eq(40.0)
    report.disk_percent.should eq(40.0)
    report.readings.find! { |item| item.name == "Swap" }.value.should eq("4 MB used")
    report.readings.find! { |item| item.name == "Memory errors" }.status.should eq("passed")
    HealthChecks.history(host.id, now, 1, false).first.report.should eq(report)
    HealthChecks.history(host.id, now, 1, true).should be_empty
    HealthChecks.trend(host.id, now).should eq([{now, 40.0, 40.0}])
    runner.calls.size.should eq(before)
    host.smart_calls.should eq(0)
    host.stats_calls.should eq(0)
    host.ping_calls.should be_empty
    Hotdish.db.reader.scalar("SELECT count(*) FROM jobs").should eq(0)
    Hotdish.db.reader.scalar("SELECT actor FROM audit_log WHERE action = 'host.health_check'").should eq("josh")
  ensure
    Hotdish::Hosts.unregister(1_i64)
  end

  it "flags memory and the fullest mount using configured thresholds and keeps historical values" do
    now = MonitoringSpec::BASE
    MonitoringSpec.set_rule("host_ram", 35.0)
    MonitoringSpec.set_rule("host_disk", 70.0)
    disks = [Hotdish::HostTypes::DiskUsage.new("/", "root", 100_i64, 20_i64), Hotdish::HostTypes::DiskUsage.new("/vms", "vms", 100_i64, 80_i64)]
    stats = MonitoringSpec.host_stats(disks: disks)
    Hotdish::Monitoring.store.record_host(1_i64, stats, now)
    report_drive(now)
    report = HealthChecks.check(1_i64, Hotdish::Audit::Actor.new("admin"), now)
    report.status.should eq("warning")
    report.readings.select { |item| item.status == "warning" }.map(&.name).should eq(["RAM", "/vms"])
    report.disk_percent.should eq(80.0)
    MonitoringSpec.set_rule("host_ram", 90.0)
    MonitoringSpec.set_rule("host_disk", 85.0)
    HealthChecks.current(1_i64, now).status.should eq("passed")
    HealthChecks.history(1_i64, now, 1, true).first.report.status.should eq("warning")
  end

  it "keeps hardware failures distinct from usage warnings" do
    now = MonitoringSpec::BASE
    raid = Hotdish::HostTypes::RaidArray.new("md1", "active", true)
    stats = MonitoringSpec.host_stats(raid: [raid], libvirtd_up: false).copy_with(hardware_corrupted_kb: 4_i64, load15: 15.2)
    Hotdish::Monitoring.store.record_host(1_i64, stats, now)
    report_drive(now, false)
    report = HealthChecks.current(1_i64, now)
    report.status.should eq("failed")
    report.readings.select { |item| item.status == "failed" }.map(&.name).should eq(["Memory errors", "RAID md1", "SMART /dev/sda", "libvirt"])
    report.readings.find! { |item| item.name == "CPU" }.status.should eq("warning")
  end

  it "doesn't turn missing, stale or incomplete data into passes" do
    now = MonitoringSpec::BASE
    HealthChecks.current(1_i64, now).status.should eq("unknown")
    Hotdish::Monitoring.store.record_host(1_i64, MonitoringSpec.host_stats, now)
    HealthChecks.current(1_i64, now).status.should eq("partial")
    report_drive(now - 4000)
    HealthChecks.current(1_i64, now).readings.map(&.value).should contain("Stale report")
    report_drive(now)
    stale = HealthChecks.current(1_i64, now + Hotdish::Monitoring::Engine.fresh_seconds + 1)
    stale.status.should eq("unknown")
    stale.ram_percent.should be_nil
    stale.sampled_at.should eq(now)
    Hotdish::Monitoring.store.record_host(1_i64, MonitoringSpec.host_stats(memory_total_kb: 0_i64, disks: [] of Hotdish::HostTypes::DiskUsage), now)
    HealthChecks.current(1_i64, now).status.should eq("partial")
  end

  it "runs once after downtime, preserves the cadence across manual checks and stops when disabled" do
    now = MonitoringSpec::BASE
    id = 1_i64
    actor = Hotdish::Audit::Actor.new("admin")
    HealthChecks.schedule(id).next_at.should be_nil
    HealthChecks.configure(id, 3600, actor, now)
    HealthChecks.configure(id, 3600, actor, now + 20)
    HealthChecks.schedule(id).next_at.should eq(now + 3600)
    HealthChecks.tick(now + 3599)
    HealthChecks.history(id, now, 1, false).should be_empty
    HealthChecks.check(id, actor, now + 3599)
    HealthChecks.tick(now + 3600)
    HealthChecks.tick(now + 3600)
    HealthChecks.tick(now + 15000)
    HealthChecks.schedule(id).next_at.should eq(now + 18000)
    entries = HealthChecks.history(id, now, 1, false)
    entries.map(&.actor).should eq([nil, nil, "admin"])
    entries.map(&.report.status).uniq!.should eq(["unknown"])
    HealthChecks.configure(id, 21600, actor, now + 15000)
    HealthChecks.schedule(id).next_at.should eq(now + 36600)
    HealthChecks.configure(id, 0, actor, now + 16000)
    HealthChecks.tick(now + 50000)
    HealthChecks.history(id, now, 1, false).size.should eq(3)
    HealthChecks.prune(now + 3600 + Hotdish::Monitoring::Period::RETENTION)
    HealthChecks.history(id, now, 1, false).size.should eq(2)
  end
end
