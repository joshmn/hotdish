require "./support/helpers"

private def metric_rows(table : String) : Array({String, String, Int64, Float64, Float64})
  rows = [] of {String, String, Int64, Float64, Float64}
  Hotdish.db.reader.query_each("SELECT subject, metric, ts, avg, max FROM #{table} ORDER BY subject, metric, ts") do |rs|
    rows << {rs.read(String), rs.read(String), rs.read(Int64), rs.read(Float64), rs.read(Float64)}
  end
  rows
end

describe Hotdish::Monitoring::Rollup do
  clock = MonitoringSpec::TestClock.new
  sink = MonitoringSpec::Sink.new

  before_each do
    clock = MonitoringSpec::TestClock.new
    sink = MonitoringSpec::Sink.new
    MonitoringSpec.reset(clock, sink)
  end

  minute = MonitoringSpec::BASE // 60 * 60

  it "writes the average and max of one minute for every subject and metric" do
    store = Hotdish::Monitoring.store
    host = MonitoringSpec::StubHost.new
    cpus = [10.0, 20.0, 60.0, 30.0]
    cpus.each_with_index do |cpu, index|
      host.stats = MonitoringSpec.host_stats(cpu: cpu)
      host.domains = [MonitoringSpec.domain_stats("web01", cpu: cpu * 2)]
      Hotdish::Monitoring::Sampler.sample(host, minute + index * 2)
    end
    host.stats = MonitoringSpec.host_stats(cpu: 99.0)
    Hotdish::Monitoring::Sampler.sample(host, minute + 60)
    Hotdish::Monitoring::Rollup.write_minute(store, minute).should eq 13
    rows = metric_rows("metrics_1m")
    host_cpu = rows.find! { |row| row[0] == "host" && row[1] == "cpu" }
    host_cpu[2].should eq minute
    host_cpu[3].should eq 30.0
    host_cpu[4].should eq 60.0
    vm_cpu = rows.find! { |row| row[0] == "vm:web01" && row[1] == "cpu" }
    vm_cpu[3].should eq 60.0
    vm_cpu[4].should eq 120.0
    rows.count { |row| row[0] == "host" }.should eq 7
    rows.count { |row| row[0] == "vm:web01" }.should eq 6
    rows.none? { |row| row[2] == minute + 60 }.should be_true
  end

  it "is idempotent when a minute is written twice" do
    host = MonitoringSpec::StubHost.new
    Hotdish::Monitoring::Sampler.sample(host, minute + 5)
    Hotdish::Monitoring::Rollup.write_minute(Hotdish::Monitoring.store, minute)
    Hotdish::Monitoring::Rollup.write_minute(Hotdish::Monitoring.store, minute)
    metric_rows("metrics_1m").size.should eq 7
  end

  it "flushes each completed minute once from the tick" do
    host = MonitoringSpec::StubHost.new
    clock.now = minute + 10
    Hotdish::Monitoring::Rollup.tick(clock.to_proc.call)
    Hotdish::Monitoring::Sampler.sample(host, minute + 20)
    clock.now = minute + 70
    Hotdish::Monitoring::Rollup.tick(clock.to_proc.call)
    metric_rows("metrics_1m").map(&.[2]).uniq.should eq [minute]
    clock.now = minute + 80
    Hotdish::Monitoring::Rollup.tick(clock.to_proc.call)
    metric_rows("metrics_1m").size.should eq 7
  end

  it "rolls complete hours of minute rows into hourly rows" do
    hour = MonitoringSpec::BASE // 3600 * 3600
    [{0, 10.0, 15.0}, {60, 20.0, 40.0}, {120, 30.0, 25.0}].each do |(offset, avg, max)|
      Hotdish.db.writer.exec("INSERT INTO metrics_1m VALUES (1, 'host', 'cpu', ?, ?, ?)", hour + offset, avg, max)
    end
    Hotdish.db.writer.exec("INSERT INTO metrics_1m VALUES (1, 'host', 'cpu', ?, 70.0, 70.0)", hour + 3600)
    Hotdish::Monitoring::Rollup.hourly(hour + 3600 + 30).should eq 1
    rows = metric_rows("metrics_1h")
    rows.size.should eq 1
    rows[0][2].should eq hour
    rows[0][3].should eq 20.0
    rows[0][4].should eq 40.0
    Hotdish::Monitoring::Rollup.hourly(hour + 3600 + 90).should eq 0
    Hotdish::Monitoring::Rollup.hourly(hour + 7200 + 30).should eq 1
    metric_rows("metrics_1h").map(&.[2]).should eq [hour, hour + 3600]
  end

  it "prunes minute rows after seven days and hour rows after ninety" do
    now = MonitoringSpec::BASE
    Hotdish.db.writer.exec("INSERT INTO metrics_1m VALUES (1, 'host', 'cpu', ?, 1.0, 1.0)", now - 7 * 86400 - 1)
    Hotdish.db.writer.exec("INSERT INTO metrics_1m VALUES (1, 'host', 'cpu', ?, 1.0, 1.0)", now - 7 * 86400 + 60)
    Hotdish.db.writer.exec("INSERT INTO metrics_1h VALUES (1, 'host', 'cpu', ?, 1.0, 1.0)", now - 90 * 86400 - 1)
    Hotdish.db.writer.exec("INSERT INTO metrics_1h VALUES (1, 'host', 'cpu', ?, 1.0, 1.0)", now - 89 * 86400)
    Hotdish::Monitoring::Rollup.prune(now).should eq({1_i64, 1_i64})
    metric_rows("metrics_1m").size.should eq 1
    metric_rows("metrics_1h").size.should eq 1
  end

  it "prunes once a day at the nightly hour" do
    day = MonitoringSpec::BASE // 86400 * 86400
    Hotdish.db.writer.exec("INSERT INTO metrics_1m VALUES (1, 'host', 'cpu', ?, 1.0, 1.0)", day - 10 * 86400)
    clock.now = day + 2 * 3600
    Hotdish::Monitoring::Rollup.tick(clock.to_proc.call)
    metric_rows("metrics_1m").size.should eq 1
    clock.now = day + 3 * 3600 + 5
    Hotdish::Monitoring::Rollup.tick(clock.to_proc.call)
    metric_rows("metrics_1m").size.should eq 0
  end
end
