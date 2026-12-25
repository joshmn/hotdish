require "./support/host_browser"
require "../monitoring/support/helpers"

private alias Health = Hotdish::Monitoring::HostHealth

describe "host health" do
  it "renders current data without saving, then records a manual check and its readings" do
    browser = HostIntakeBrowser.session
    now = Time.utc.to_unix
    disks = [Hotdish::HostTypes::DiskUsage.new("/<unsafe>", "vg0", 100_i64, 93_i64)]
    Hotdish::Monitoring.store.record_host(1_i64, MonitoringSpec.host_stats(disks: disks), now)
    overview = browser.get("/hosts/1").body
    overview.should contain(%(action="/hosts/1/health/check"))
    page = browser.get("/hosts/1/health")
    page.status.should eq(200)
    page.body.should contain("Run health check")
    page.body.should contain("Routine checks")
    page.body.should contain("93% used")
    page.body.should contain("/&lt;unsafe&gt;")
    page.body.should_not contain("<unsafe>")
    page.body.should contain("No checks saved")
    fragment = browser.get("/hosts/1/health/fresh")
    fragment.body.should contain("Current readings")
    fragment.body.should_not contain("Check log")
    fragment.headers["Cache-Control"].should eq("no-store")
    Health.history(1_i64, 0_i64, 1, false).should be_empty
    saved = browser.post("/hosts/1/health/check", {} of String => String)
    saved.headers["Location"].should eq("/hosts/1/health")
    Hotdish::Monitoring.store.record_host(1_i64, MonitoringSpec.host_stats, now)
    log = browser.get("/hosts/1/health?issues=1").body
    log.should contain("Manual by admin")
    log.should contain("93% used")
    log.should contain("40% used")
    log.should_not contain("<unsafe>")
  end

  it "schedules per host, records missed data while offline and removes the history with the host" do
    id = SpecSupport.add_remote_host("rack")
    browser = HostIntakeBrowser.session
    clock = MonitoringSpec::TestClock.new
    Hotdish::Monitoring.clock = clock.to_proc
    path = "/hosts/#{id}/health"
    browser.post("#{path}/schedule", {"interval_seconds" => "3600"}).headers["Location"].should eq(path)
    browser.post("#{path}/schedule", {"interval_seconds" => "5"})
    Health.schedule(id).interval_seconds.should eq(3600)
    Health.schedule(1_i64).interval_seconds.should eq(0)
    browser.get(path).body.should contain("Next check")
    clock.advance(3600)
    Health.tick
    entry = Health.history(id, 0_i64, 1, false).first
    entry.report.status.should eq("unknown")
    entry.report.readings.first.value.should eq("Offline")
    browser.get(path).body.should contain("Routine</span>")
    Hotdish::Monitoring.store.record_host(id, MonitoringSpec.host_stats, clock.now)
    Hotdish::Monitoring.store.store_smart(id, Hotdish::Monitoring::Store::SmartCache.new([] of Hotdish::HostTypes::SmartReport, clock.now + 3600, clock.now))
    Hotdish::Hosts::Removal.delete(id)
    Hotdish::Monitoring.store.smart(id).should be_nil
    Hotdish::Monitoring.store.latest_host(id).should be_nil
    Health.schedule(id).next_at.should be_nil
    Health.history(id, 0_i64, 1, false).should be_empty
    browser.get(path).status.should eq(404)
  end

  it "never sends a command to a remote host and stops trusting its sample when disconnected" do
    id = SpecSupport.add_remote_host("remote", "aa" * 32, "online")
    registry = Hotdish::Remote::Controller.registry
    remote = registry.remote_for(id, "remote")
    transport, peer = Hotdish::Remote::MemoryTransport.pair
    remote.attach(transport)
    Hotdish::Monitoring.store.record_host(id, MonitoringSpec.host_stats, Time.utc.to_unix)
    browser = HostIntakeBrowser.session
    browser.post("/hosts/#{id}/health/check", {} of String => String)
    Health.history(id, 0_i64, 1, false).first.report.ram_percent.should eq(40.0)
    expect_raises(Hotdish::Remote::Transport::Timeout) { peer.receive(5.milliseconds) }
    remote.disconnect
    Health.current(id).status.should eq("unknown")
  ensure
    registry.try(&.forget(id)) if id
  end

  it "shows the next routine check, the trend and older pages without touching the host" do
    id = 1_i64
    browser = HostIntakeBrowser.session
    path = "/hosts/1/health"
    clock = MonitoringSpec::TestClock.new
    Hotdish::Monitoring.clock = clock.to_proc
    browser.post("#{path}/schedule", {"interval_seconds" => "86400"})
    22.times do
      clock.advance(86400)
      Hotdish::Monitoring.store.record_host(id, MonitoringSpec.host_stats, clock.now)
      Health.tick
    end
    browser.get("#{path}?range=30d").body.should contain("Older checks")
    browser.get("#{path}?range=7d").body.should_not contain("Older checks")
    page = browser.get("#{path}?range=90d&page=2").body
    page.should contain("Newer checks")
    page.should contain("data-health-trend")
    page.scan(/<details class="border-top py-3"/).size.should eq(2)
    fragment = browser.get("#{path}/fresh")
    fragment.headers["X-Health-Last"].should eq(Health.last_id(id).to_s)
    fragment.headers["X-Health-Next"].should eq(Time.unix(clock.now + 86400).to_local.to_s("%b %-d, %H:%M"))
  end

  it "enforces authentication, CSRF, token scope and host identity" do
    session = HostIntakeBrowser.session
    session.csrf = nil
    session.post("/hosts/1/health/schedule", {"interval_seconds" => "3600"}).status.should eq(403)
    session.post("/hosts/1/health/check", {} of String => String).status.should eq(403)
    api = "/api/v1/hosts/local/health"
    HostIntakeBrowser.new.get(api).status.should eq(401)
    read = HostIntakeBrowser.token("read")
    read.get(api).json["status"].as_s.should eq("unknown")
    read.get("/api/v1/hosts/missing/health").status.should eq(404)
    read.post("#{api}/check", {} of String => String).status.should eq(403)
    Health.history(1_i64, 0_i64, 1, false).should be_empty
    full = HostIntakeBrowser.token
    full.post("#{api}/check", {} of String => String).json["status"].as_s.should eq("unknown")
    Health.history(1_i64, 0_i64, 1, false).size.should eq(1)
  end
end
