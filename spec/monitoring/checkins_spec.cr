require "./support/helpers"

describe "monitoring with a slower sample time" do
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

  it "widens freshness and slop with the sample time and never goes below the old values" do
    Hotdish::Monitoring::Engine.fresh_seconds.should eq 30
    Hotdish::Monitoring::Engine.sample_slop.should eq 4
    Hotdish::Settings.set("agent.sample_seconds", "30")
    Hotdish::Monitoring::Engine.fresh_seconds.should eq 90
    Hotdish::Monitoring::Engine.sample_slop.should eq 32
  end

  it "still fires host_ram when samples are 30 seconds apart" do
    Hotdish::Settings.set("agent.sample_seconds", "30")
    host.stats = MonitoringSpec.host_stats(memory_used_kb: 9_500_000_i64)
    start = clock.now
    (0..10).each { |step| Hotdish::Monitoring::Sampler.sample(host, start + step * 30) }
    clock.now = start + 320
    Hotdish::Monitoring::Engine.run
    Hotdish::Monitoring::Alerts.firing_for("host_ram").map(&.subject).should eq ["host:local"]
  end

  it "steps live charts at the sample time so points don't read as gaps" do
    now = clock.now
    Hotdish::Monitoring::Sampler.sample(host, now)
    Hotdish::Monitoring.series(1_i64, "host", "cpu", Hotdish::Monitoring::Period.preset("5m", now), now).step.should eq 10
    Hotdish::Settings.set("agent.sample_seconds", "30")
    series = Hotdish::Monitoring.series(1_i64, "host", "cpu", Hotdish::Monitoring::Period.preset("5m", now), now)
    series.step.should eq 30
    series.source.should eq "live"
  end

  it "clamps out of range values from the command line" do
    Hotdish::Settings.set("agent.sample_seconds", "1")
    Hotdish::Checkins.sample_seconds.should eq 2
    Hotdish::Settings.set("agent.sample_seconds", "600")
    Hotdish::Checkins.sample.should eq 60.seconds
    Hotdish::Settings.set("agent.heartbeat_seconds", "1")
    Hotdish::Checkins.heartbeat_seconds.should eq 2
  end
end
