require "./support/helpers"

describe "Hotdish::Monitoring.history" do
  clock = MonitoringSpec::TestClock.new
  sink = MonitoringSpec::Sink.new

  before_each do
    clock = MonitoringSpec::TestClock.new
    sink = MonitoringSpec::Sink.new
    MonitoringSpec.reset(clock, sink)
  end

  now = MonitoringSpec::BASE

  it "reads the ring buffer for ranges up to an hour" do
    store = Hotdish::Monitoring.store
    host = MonitoringSpec::StubHost.new
    [100.0, 200.0, 300.0].each_with_index do |cpu, index|
      host.stats = MonitoringSpec.host_stats(cpu: cpu)
      Hotdish::Monitoring::Sampler.sample(host, now - 4 + index * 2)
    end
    Hotdish.db.writer.exec("INSERT INTO metrics_1m VALUES (1, 'host', 'cpu', ?, 1.0, 1.0)", now - 1800)
    points = Hotdish::Monitoring.history(1_i64, "host", "cpu", 10.minutes)
    points.should eq [{now - 4, 100.0}, {now - 2, 200.0}, {now, 300.0}]
  end

  it "limits ring results to the requested window" do
    host = MonitoringSpec::StubHost.new
    10.times do |index|
      host.stats = MonitoringSpec.host_stats(cpu: index.to_f)
      Hotdish::Monitoring::Sampler.sample(host, now - 18 + index * 2)
    end
    Hotdish::Monitoring.history(1_i64, "host", "cpu", 6.seconds).map(&.[1]).should eq [6.0, 7.0, 8.0, 9.0]
  end

  it "fills the start of an hour range from minute rows when the ring is young" do
    host = MonitoringSpec::StubHost.new
    Hotdish::Monitoring::Sampler.sample(host, now)
    Hotdish.db.writer.exec("INSERT INTO metrics_1m VALUES (1, 'host', 'cpu', ?, 5.0, 9.0)", now - 1800)
    Hotdish.db.writer.exec("INSERT INTO metrics_1m VALUES (1, 'host', 'cpu', ?, 6.0, 9.0)", now - 7200)
    points = Hotdish::Monitoring.history(1_i64, "host", "cpu", 1.hour)
    points.should eq [{now - 1800, 5.0}, {now, 10.0}]
  end

  it "returns minute rows and live points in ascending time order" do
    host = MonitoringSpec::StubHost.new
    Hotdish.db.writer.exec("INSERT INTO metrics_1m VALUES (1, 'host', 'cpu', ?, 6.0, 9.0)", now - 600)
    Hotdish.db.writer.exec("INSERT INTO metrics_1m VALUES (1, 'host', 'cpu', ?, 5.0, 9.0)", now - 1800)
    Hotdish::Monitoring::Sampler.sample(host, now - 2)
    Hotdish::Monitoring::Sampler.sample(host, now)
    times = Hotdish::Monitoring.history(1_i64, "host", "cpu", 1.hour).map(&.[0])
    times.should eq times.sort
    times.size.should eq 4
  end

  it "keeps a five minute range to live samples" do
    host = MonitoringSpec::StubHost.new
    Hotdish::Monitoring::Sampler.sample(host, now)
    Hotdish.db.writer.exec("INSERT INTO metrics_1m VALUES (1, 'host', 'cpu', ?, 5.0, 9.0)", now - 120)
    Hotdish::Monitoring.history(1_i64, "host", "cpu", 5.minutes).map(&.[0]).should eq [now]
  end

  it "reports the spacing a chart should expect between points" do
    Hotdish::Monitoring.step(5.minutes).should eq 10
    Hotdish::Monitoring.step(1.hour).should eq 60
    Hotdish::Monitoring.step(24.hours).should eq 144
    Hotdish::Monitoring.step(7.days).should eq 1008
    Hotdish::Monitoring.step(90.days).should eq 12960
  end

  it "reads minute rows for ranges between an hour and seven days" do
    [{now - 3 * 3600, 1.0}, {now - 2 * 3600, 2.0}, {now - 30, 3.0}, {now - 25 * 3600, 99.0}].each do |(ts, avg)|
      Hotdish.db.writer.exec("INSERT INTO metrics_1m VALUES (1, 'host', 'cpu', ?, ?, 50.0)", ts, avg)
    end
    Hotdish.db.writer.exec("INSERT INTO metrics_1h VALUES (1, 'host', 'cpu', ?, 77.0, 77.0)", now - 3600)
    Hotdish::Monitoring.history(1_i64, "host", "cpu", 24.hours).map(&.[1]).should eq [1.0, 2.0, 3.0]
    Hotdish::Monitoring.history(1_i64, "host", "cpu", 7.days).map(&.[1]).should eq [99.0, 1.0, 2.0, 3.0]
  end

  it "reads hourly rows beyond seven days" do
    Hotdish.db.writer.exec("INSERT INTO metrics_1h VALUES (1, 'host', 'cpu', ?, 11.0, 12.0)", now - 20 * 86400)
    Hotdish.db.writer.exec("INSERT INTO metrics_1h VALUES (1, 'vm:web01', 'cpu', ?, 22.0, 23.0)", now - 20 * 86400)
    Hotdish.db.writer.exec("INSERT INTO metrics_1m VALUES (1, 'host', 'cpu', ?, 5.0, 5.0)", now - 60)
    Hotdish::Monitoring.history(1_i64, "host", "cpu", 90.days).should eq [{now - 20 * 86400, 11.0}]
    Hotdish::Monitoring.history(1_i64, "vm:web01", "cpu", 90.days).should eq [{now - 20 * 86400, 22.0}]
    Hotdish::Monitoring.history(2_i64, "host", "cpu", 90.days).should be_empty
  end

  it "downsamples to at most about 600 points" do
    7200.times do |index|
      Hotdish.db.writer.exec("INSERT INTO metrics_1m VALUES (1, 'host', 'cpu', ?, ?, ?)", now - 7200 * 60 + index * 60, index.to_f, index.to_f)
    end
    points = Hotdish::Monitoring.history(1_i64, "host", "cpu", 7.days)
    points.size.should be <= 601
    points.size.should be > 300
    points.map(&.[0]).should eq points.map(&.[0]).sort
  end

  it "averages inside each bucket and aligns buckets to a fixed grid" do
    raw = (0...1200).map { |index| {1000_i64 + index, index.to_f} }
    result = Hotdish::Monitoring.downsample(raw, 1000_i64, 2200_i64, 600)
    result.size.should eq 600
    result.first.should eq({1000_i64, 0.5})
    result[1].should eq({1002_i64, 2.5})
    shifted = Hotdish::Monitoring.downsample(raw, 1000_i64, 2201_i64, 600)
    shifted.map(&.[0]).each { |ts| (ts % 3).should eq 0 }
  end

  it "returns points untouched when they already fit" do
    raw = [{1_i64, 1.0}, {2_i64, 2.0}]
    Hotdish::Monitoring.downsample(raw, 0_i64, 10_i64, 600).should eq raw
  end
end
