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

  it "picks a source and bucket width for every preset" do
    expected = {
      "5m"  => {"live", 2, 150},
      "15m" => {"live", 2, 450},
      "30m" => {"live", 4, 450},
      "1h"  => {"live", 6, 600},
      "3h"  => {"1m", 60, 180},
      "6h"  => {"1m", 60, 360},
      "12h" => {"1m", 120, 360},
      "24h" => {"1m", 180, 480},
      "3d"  => {"1m", 600, 432},
      "7d"  => {"1m", 1200, 504},
      "14d" => {"1h", 3600, 336},
      "30d" => {"1h", 7200, 360},
      "90d" => {"1h", 14400, 540},
    }
    expected.keys.should eq Hotdish::Monitoring::Period.keys
    samples = {"live" => 2_i64, "1m" => 60_i64, "1h" => 3600_i64}
    expected.each do |key, (source, width, points)|
      period = Hotdish::Monitoring::Period.preset(key, now)
      Hotdish::Monitoring.source_for(period.from, period.to, now).should eq source
      Hotdish::Monitoring.bucket_width(period.span, samples[source]).should eq width
      (period.span // width).should eq points
    end
  end

  it "keeps the ring window and retention in line with the ring buffer and rollup" do
    Hotdish::Monitoring::LIVE_SECONDS.should eq 3600
    Hotdish::Monitoring::Period::RETENTION.should eq Hotdish::Monitoring::Rollup::HOUR_RETENTION
  end

  it "uses the ring only when the whole window is inside the last hour" do
    Hotdish::Monitoring.source_for(now - 600, now, now).should eq "live"
    Hotdish::Monitoring.source_for(now - 3600, now - 3000, now).should eq "live"
    Hotdish::Monitoring.source_for(now - 4000, now - 3500, now).should eq "1m"
    Hotdish::Monitoring.source_for(now - 7 * 86400, now - 6 * 86400, now).should eq "1m"
    Hotdish::Monitoring.source_for(now - 8 * 86400, now - 7 * 86400, now).should eq "1h"
    Hotdish::Monitoring.source_for(now - 8 * 86400, now, now).should eq "1h"
  end

  it "reports the native step when the data already fits" do
    host = MonitoringSpec::StubHost.new
    Hotdish::Monitoring::Sampler.sample(host, now)
    Hotdish.db.writer.exec("INSERT INTO metrics_1m VALUES (1, 'host', 'cpu', ?, 5.0, 9.0)", now - 3 * 3600)
    Hotdish.db.writer.exec("INSERT INTO metrics_1h VALUES (1, 'host', 'cpu', ?, 5.0, 9.0)", now - 20 * 86400)
    {"5m" => {10, "live"}, "15m" => {10, "live"}, "6h" => {60, "1m"}, "7d" => {60, "1m"}, "14d" => {3600, "1h"}, "90d" => {3600, "1h"}}.each do |key, (step, source)|
      series = Hotdish::Monitoring.series(1_i64, "host", "cpu", Hotdish::Monitoring::Period.preset(key, now), now)
      series.step.should eq step
      series.source.should eq source
      series.from.should eq now - Hotdish::Monitoring::RANGES[key].total_seconds.to_i64
      series.to.should eq now
    end
  end

  it "steps at a minute when a ring range is backfilled from minute rows" do
    host = MonitoringSpec::StubHost.new
    Hotdish::Monitoring::Sampler.sample(host, now)
    Hotdish.db.writer.exec("INSERT INTO metrics_1m VALUES (1, 'host', 'cpu', ?, 5.0, 9.0)", now - 1500)
    series = Hotdish::Monitoring.series(1_i64, "host", "cpu", Hotdish::Monitoring::Period.preset("30m", now), now)
    series.source.should eq "live"
    series.step.should eq 60
    series.points.size.should eq 2
  end

  it "buckets a full ring to 4 and 6 second points for 30 minutes and an hour" do
    host = MonitoringSpec::StubHost.new
    1800.times do |index|
      host.stats = MonitoringSpec.host_stats(cpu: (index % 10).to_f)
      Hotdish::Monitoring::Sampler.sample(host, now - 3598 + index * 2)
    end
    half = Hotdish::Monitoring.series(1_i64, "host", "cpu", Hotdish::Monitoring::Period.preset("30m", now), now)
    half.step.should eq 10
    half.points.size.should be_close(450, 1)
    half.points.each { |(ts, _)| (ts % 4).should eq 0 }
    hour = Hotdish::Monitoring.series(1_i64, "host", "cpu", Hotdish::Monitoring::Period.preset("1h", now), now)
    hour.step.should eq 10
    hour.points.size.should be_close(600, 1)
    quarter = Hotdish::Monitoring.series(1_i64, "host", "cpu", Hotdish::Monitoring::Period.preset("15m", now), now)
    quarter.points.size.should eq 451
    quarter.step.should eq 10
  end

  it "buckets dense minute rows for 24 hours and hour rows for 90 days" do
    Hotdish.db.transaction do |conn|
      1440.times { |index| conn.exec("INSERT INTO metrics_1m VALUES (1, 'host', 'cpu', ?, 1.0, 1.0)", now - 86400 + 60 + index * 60) }
      2160.times { |index| conn.exec("INSERT INTO metrics_1h VALUES (1, 'host', 'cpu', ?, 2.0, 2.0)", now - 90 * 86400 + 3600 + index * 3600) }
    end
    day = Hotdish::Monitoring.series(1_i64, "host", "cpu", Hotdish::Monitoring::Period.preset("24h", now), now)
    day.source.should eq "1m"
    day.step.should eq 180
    day.points.size.should be_close(480, 1)
    six = Hotdish::Monitoring.series(1_i64, "host", "cpu", Hotdish::Monitoring::Period.preset("6h", now), now)
    six.step.should eq 60
    six.points.size.should eq 361
    quarter = Hotdish::Monitoring.series(1_i64, "host", "cpu", Hotdish::Monitoring::Period.preset("90d", now), now)
    quarter.source.should eq "1h"
    quarter.step.should eq 14400
    quarter.points.size.should be_close(540, 1)
    quarter.points.all? { |(_, value)| value == 2.0 }.should be_true
  end

  it "reads hour rows for a short custom window older than seven days" do
    Hotdish.db.writer.exec("INSERT INTO metrics_1m VALUES (1, 'host', 'cpu', ?, 5.0, 9.0)", now - 8 * 86400)
    Hotdish.db.writer.exec("INSERT INTO metrics_1h VALUES (1, 'host', 'cpu', ?, 7.0, 9.0)", now - 8 * 86400)
    series = Hotdish::Monitoring.series(1_i64, "host", "cpu", now - 8 * 86400 - 3600, now - 8 * 86400 + 3600, now)
    series.source.should eq "1h"
    series.points.should eq [{now - 8 * 86400, 7.0}]
  end

  it "reads minute rows for a custom window inside the last week" do
    Hotdish.db.writer.exec("INSERT INTO metrics_1m VALUES (1, 'host', 'cpu', ?, 5.0, 9.0)", now - 2 * 86400)
    series = Hotdish::Monitoring.series(1_i64, "host", "cpu", now - 2 * 86400 - 600, now - 2 * 86400 + 600, now)
    series.source.should eq "1m"
    series.step.should eq 60
    series.points.should eq [{now - 2 * 86400, 5.0}]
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
    result = Hotdish::Monitoring.downsample(raw, 2_i64)
    result.size.should eq 600
    result.first.should eq({1000_i64, 0.5})
    result[1].should eq({1002_i64, 2.5})
    shifted = Hotdish::Monitoring.downsample(raw, 3_i64)
    shifted.map(&.[0]).each { |ts| (ts % 3).should eq 0 }
  end

  it "returns points untouched when they already fit" do
    raw = [{1_i64, 1.0}, {2_i64, 2.0}]
    Hotdish::Monitoring.downsample(raw, 1_i64).should eq raw
  end
end
