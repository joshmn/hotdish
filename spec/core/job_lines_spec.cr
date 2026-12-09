require "../spec_helper"

module JobLinesSpec
  def self.job(created_at : Int64 = Time.utc.to_unix, log : String = "") : Int64
    Hotdish.db.writer.exec(<<-SQL, log, created_at, created_at).last_insert_id
      INSERT INTO jobs (host_id, kind, status, params, log, actor, created_at, started_at)
      VALUES (1, 'vm.create', 'running', '{}', ?, 'josh', ?, ?)
      SQL
  end

  def self.ms(text : String) : Int64
    Time.parse_utc(text, "%Y-%m-%d %H:%M:%S").to_unix_ms
  end
end

describe Hotdish::Jobs::Lines do
  it "stamps the time alone on the job's first day and adds the date after that" do
    day_of = Time.parse_utc("2026-12-08 23:59:00", "%Y-%m-%d %H:%M:%S").to_unix
    Hotdish::Jobs::Lines.stamp(JobLinesSpec.ms("2026-12-08 23:59:30"), day_of, Time::Location::UTC).should eq("23:59:30")
    Hotdish::Jobs::Lines.stamp(JobLinesSpec.ms("2026-12-09 00:00:05"), day_of, Time::Location::UTC).should eq("Dec 9 00:00:05")
  end

  it "names the host in front of lines a host wrote" do
    day_of = Time.parse_utc("2026-12-08 10:00:00", "%Y-%m-%d %H:%M:%S").to_unix
    line = Hotdish::Jobs::Line.new("copying the disk", JobLinesSpec.ms("2026-12-08 10:00:07"), 2_i64, "rack")
    Hotdish::Jobs::Lines.format(line, day_of, Time::Location::UTC).should eq("10:00:07 rack: copying the disk")
    Hotdish::Jobs::Lines.format(line.copy_with(source: nil), day_of, Time::Location::UTC).should eq("10:00:07 copying the disk")
  end

  it "cuts a very long line short and says how long it was" do
    clipped = Hotdish::Jobs::Lines.clip("x" * 5000)
    clipped.should start_with("x" * 4096)
    clipped.should end_with("(cut short, the whole line was 5000 characters)")
  end

  it "orders lines by when they happened, not when they arrived" do
    job_id = JobLinesSpec.job
    reporter = Hotdish::Jobs::DatabaseReporter.new(job_id)
    now = Hotdish::Jobs::Line.now_ms
    reporter.relay(Hotdish::Jobs::Line.new("second", now - 1_000, 2_i64, "rack", "r", 2_i64))
    reporter.relay(Hotdish::Jobs::Line.new("first", now - 5_000, 2_i64, "rack", "r", 1_i64))
    reporter.log("third")
    Hotdish::Jobs.find(job_id).not_nil!.lines.map(&.text).should eq(["first", "second", "third"])
  end

  it "keeps a line from the same host and step once" do
    job_id = JobLinesSpec.job
    reporter = Hotdish::Jobs::DatabaseReporter.new(job_id)
    line = Hotdish::Jobs::Line.new("once", Hotdish::Jobs::Line.now_ms, 2_i64, "rack", "r", 1_i64)
    reporter.store(line).should be_true
    reporter.store(line).should be_false
    reporter.relay(line)
    Hotdish::Jobs.find(job_id).not_nil!.lines.size.should eq(1)
  end

  it "keeps a host's wrong clock inside the job's run" do
    created = Time.utc.to_unix - 600
    job_id = JobLinesSpec.job(created)
    reporter = Hotdish::Jobs::DatabaseReporter.new(job_id)
    reporter.relay(Hotdish::Jobs::Line.new("from the past", (created - 86_400) * 1000, 2_i64, "rack"))
    reporter.relay(Hotdish::Jobs::Line.new("from the future", Hotdish::Jobs::Line.now_ms + 3_600_000, 2_i64, "rack"))
    reporter.relay(Hotdish::Jobs::Line.new("panel line", (created - 86_400) * 1000))
    lines = Hotdish::Jobs.find(job_id).not_nil!.lines.to_h { |line| {line.text, line.at_ms} }
    lines["from the past"].should eq((created - 60) * 1000)
    lines["from the future"].should be <= Hotdish::Jobs::Line.now_ms + 60_000
    lines["panel line"].should eq((created - 86_400) * 1000)
  end

  it "shows a log from before the change ahead of the new lines" do
    job_id = JobLinesSpec.job(log: "10:00:00 old line\n")
    Hotdish::Jobs::DatabaseReporter.new(job_id).log("new line")
    log = Hotdish::Jobs.find(job_id).not_nil!.log
    log.should start_with("10:00:00 old line\n")
    log.should match(/\n\d\d:\d\d:\d\d new line\n\z/)
  end

  it "sends the formatted line to the job page as it's written" do
    job_id = JobLinesSpec.job
    subscription = Hotdish::Events.hub.subscribe
    Hotdish::Events.hub.listen(subscription, "job:#{job_id}")
    Hotdish::Jobs::DatabaseReporter.new(job_id).relay(Hotdish::Jobs::Line.new("hello", Hotdish::Jobs::Line.now_ms, 2_i64, "rack", "r", 1_i64))
    message = JSON.parse(subscription.channel.receive)
    message["data"]["line"].as_s.should match(/\A\d\d:\d\d:\d\d rack: hello\z/)
    message["data"]["source"].as_s.should eq("rack")
  ensure
    subscription.try { |sub| Hotdish::Events.hub.unsubscribe(sub) }
  end
end

describe Hotdish::JSONLogFormatter do
  it "writes the job's context on log lines from inside a job" do
    io = IO::Memory.new
    backend = Log::IOBackend.new(io, formatter: Hotdish::JSONLogFormatter, dispatcher: :sync)
    log = Log.new("jobs", backend, :info)
    Log.with_context(job_id: 7_i64, job_kind: "backup", host_id: 1_i64, vm: nil) do
      log.info { "job 7 failed" }
    end
    entry = JSON.parse(io.to_s)
    entry["job_id"].as_s.should eq("7")
    entry["job_kind"].as_s.should eq("backup")
    entry["host_id"].as_s.should eq("1")
    entry["vm"]?.should be_nil
  end
end
