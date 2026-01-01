require "./support/helpers"

private def minute_row(subject : String, metric : String, ts : Int64, value : Float64) : Nil
  Hotdish.db.writer.exec("INSERT INTO metrics_1m VALUES (1, ?, ?, ?, ?, ?)", subject, metric, ts, value, value)
end

private def hour_row(subject : String, metric : String, ts : Int64, value : Float64) : Nil
  Hotdish.db.writer.exec("INSERT INTO metrics_1h VALUES (1, ?, ?, ?, ?, ?)", subject, metric, ts, value, value)
end

private def stored_days : Array({String, Int64, Float64, Float64})
  rows = [] of {String, Int64, Float64, Float64}
  Hotdish.db.reader.query_each("SELECT subject, day, rx_bytes, tx_bytes FROM bandwidth_daily ORDER BY subject, day") do |rs|
    rows << {rs.read(String), rs.read(Int64), rs.read(Float64), rs.read(Float64)}
  end
  rows
end

describe Hotdish::Monitoring::Bandwidth do
  clock = MonitoringSpec::TestClock.new
  sink = MonitoringSpec::Sink.new
  bandwidth = Hotdish::Monitoring::Bandwidth
  day = Hotdish::Monitoring::Bandwidth::DAY

  before_each do
    clock = MonitoringSpec::TestClock.new
    sink = MonitoringSpec::Sink.new
    MonitoringSpec.reset(clock, sink)
  end

  now = MonitoringSpec::BASE
  today = now // 86_400 * 86_400

  it "adds up minute rates into bytes per day" do
    minute_row("vm:web01", "net_rx", today + 60, 100.0)
    minute_row("vm:web01", "net_rx", today + 120, 50.0)
    minute_row("vm:web01", "net_tx", today + 60, 10.0)
    minute_row("vm:web01", "cpu", today + 60, 99.0)
    bandwidth.refresh(today, today + day)
    stored_days.should eq [{"vm:web01", today, 9000.0, 600.0}]
  end

  it "backfills old days from hourly rows and recent days from minute rows" do
    hour_row("vm:web01", "net_rx", today - 20 * day, 10.0)
    hour_row("vm:web01", "net_tx", today - 20 * day + 3600, 1.0)
    minute_row("vm:web01", "net_rx", today - day + 60, 2.0)
    bandwidth.roll(now)
    stored_days.should eq [
      {"vm:web01", today - 20 * day, 36_000.0, 3600.0},
      {"vm:web01", today - day, 120.0, 0.0},
    ]
  end

  it "reads stored days and live minute rows together" do
    Hotdish.db.writer.exec("INSERT INTO bandwidth_daily VALUES (1, 'vm:web01', ?, 1000.0, 500.0)", today - 10 * day)
    minute_row("vm:web01", "net_rx", today + 60, 1.0)
    minute_row("vm:web01", "net_tx", today + 60, 2.0)
    days = bandwidth.days(1_i64, "vm:web01", today - 30 * day, today + day, now)
    days.map(&.day).should eq [today - 10 * day, today]
    days.last.rx.should eq 60.0
    days.last.tx.should eq 120.0
    bandwidth.total(1_i64, "vm:web01", today - 30 * day, today + day, now).rx.should eq 1060.0
  end

  it "sums every VM on a host and leaves the host's own interfaces out" do
    minute_row("vm:web01", "net_rx", today + 60, 1.0)
    minute_row("vm:db01", "net_rx", today + 60, 3.0)
    minute_row("host", "net_rx", today + 60, 1000.0)
    bandwidth.total(1_i64, nil, today, today + day, now).rx.should eq 240.0
    bandwidth.by_subject(1_i64, today, today + day, now).map(&.subject).should eq ["vm:db01", "vm:web01"]
  end

  it "lists months back to the first recorded day" do
    Hotdish.db.writer.exec("INSERT INTO bandwidth_daily VALUES (1, 'vm:web01', ?, 1.0, 1.0)", today - 70 * day)
    months = bandwidth.months(1_i64, "vm:web01", Time.unix(now))
    months.first.should eq bandwidth.month_start(Time.unix(now))
    months.last.should eq bandwidth.month_start(Time.unix(today - 70 * day))
  end

  it "prunes days past retention" do
    Hotdish.db.writer.exec("INSERT INTO bandwidth_daily VALUES (1, 'vm:web01', ?, 1.0, 1.0)", today - Hotdish::Monitoring::Bandwidth::RETENTION - day)
    bandwidth.prune(now).should eq 1
  end
end
