require "./remote_helper"
require "../../src/hotdish/backups/agent_scheduler"

alias JLProtocol = Hotdish::Remote::Protocol

module JobLogsSpec
  def self.job(host_id : Int64, status : String = "running", created_at : Int64 = Time.utc.to_unix - 60) : Int64
    Hotdish.db.writer.exec(<<-SQL, host_id, status, created_at, created_at).last_insert_id
      INSERT INTO jobs (host_id, vm_name, kind, status, params, actor, created_at, started_at)
      VALUES (?, 'web01', 'vm.create', ?, '{}', 'josh', ?, ?)
      SQL
  end

  def self.apply(applier : Hotdish::Remote::EventApplier, payload : JLProtocol::JobEvent, seq : Int64 = 0_i64) : Nil
    applier.apply(JLProtocol::Event.new(seq, "job", JSON.parse(payload.to_json), seq > 0 ? "ev-#{seq}" : "live"))
  end

  def self.texts(job_id : Int64) : Array(String)
    Hotdish::Jobs.find(job_id).not_nil!.lines.map(&.text)
  end

  def self.entries(*texts : String, from : Int64 = 1_i64, at : Int64 = Hotdish::Jobs::Line.now_ms - 30_000) : Array(JLProtocol::LogLine)
    texts.to_a.map_with_index { |text, index| JLProtocol::LogLine.new(from + index, at + index * 1000, text) }
  end
end

describe "job logs from hosts" do
  it "keeps the time the host wrote a line and says which host wrote it" do
    host_id = SpecSupport.add_remote_host("rack")
    job_id = JobLogsSpec.job(host_id)
    applier = Hotdish::Remote::EventApplier.new(host_id, "rack")
    written = Hotdish::Jobs::Line.now_ms - 20_000
    JobLogsSpec.apply(applier, JLProtocol::JobEvent.new("log", job_id, line: "copying the disk", ref: "r1", seq: 1_i64, at_ms: written))
    line = Hotdish::Jobs.find(job_id).not_nil!.lines.first
    line.at_ms.should eq(written)
    line.source.should eq("rack")
    Hotdish::Jobs.find(job_id).not_nil!.log.should contain("rack: copying the disk")
  end

  it "fills in lines that never arrived live without losing the panel's own lines" do
    host_id = SpecSupport.add_remote_host("rack")
    job_id = JobLogsSpec.job(host_id)
    applier = Hotdish::Remote::EventApplier.new(host_id, "rack")
    entries = JobLogsSpec.entries("one", "two", "three")
    Hotdish::Jobs::DatabaseReporter.new(job_id).relay(Hotdish::Jobs::Line.new("asked rack to create web01", entries.first.at_ms - 1000))
    JobLogsSpec.apply(applier, JLProtocol::JobEvent.new("log", job_id, line: "one", ref: "r1", seq: 1_i64, at_ms: entries[0].at_ms))
    JobLogsSpec.apply(applier, JLProtocol::JobEvent.new("status", job_id, status: "succeeded", ref: "r1", log: "old text", lines: entries), 5_i64)
    JobLogsSpec.texts(job_id).should eq(["asked rack to create web01", "one", "two", "three"])
    Hotdish::Jobs.find(job_id).not_nil!.status.should eq("succeeded")
    JobLogsSpec.apply(applier, JLProtocol::JobEvent.new("status", job_id, status: "succeeded", ref: "r1", lines: entries), 6_i64)
    JobLogsSpec.texts(job_id).size.should eq(4)
  end

  it "says how many lines a host dropped from the start of a long log" do
    host_id = SpecSupport.add_remote_host("rack")
    job_id = JobLogsSpec.job(host_id)
    applier = Hotdish::Remote::EventApplier.new(host_id, "rack")
    JobLogsSpec.apply(applier, JLProtocol::JobEvent.new("log", job_id, line: "two", ref: "r1", seq: 2_i64, at_ms: Hotdish::Jobs::Line.now_ms - 40_000))
    JobLogsSpec.apply(applier, JLProtocol::JobEvent.new("lines", job_id, ref: "r1", lines: JobLogsSpec.entries("five", "six", from: 5_i64)), 3_i64)
    JobLogsSpec.texts(job_id).should eq(["two", "rack only kept the end of this log, 3 earlier lines are gone", "five", "six"])
  end

  it "takes the host's result when it arrives after the panel gave up, and says so" do
    host_id = SpecSupport.add_remote_host("rack")
    job_id = JobLogsSpec.job(host_id)
    Hotdish::Jobs.finish(job_id, "failed", "rack didn't answer provision before it timed out")
    applier = Hotdish::Remote::EventApplier.new(host_id, "rack")
    JobLogsSpec.apply(applier, JLProtocol::JobEvent.new("status", job_id, status: "succeeded", ref: "r1", lines: JobLogsSpec.entries("done")), 9_i64)
    job = Hotdish::Jobs.find(job_id).not_nil!
    job.status.should eq("succeeded")
    job.error.should be_nil
    job.log.should contain("rack says this job succeeded. The panel had already marked it failed, so it's succeeded now")
  end

  it "leaves a finished job alone when the host agrees with it" do
    host_id = SpecSupport.add_remote_host("rack")
    job_id = JobLogsSpec.job(host_id)
    Hotdish::Jobs.finish(job_id, "failed", "boom", 1_000_i64)
    applier = Hotdish::Remote::EventApplier.new(host_id, "rack")
    JobLogsSpec.apply(applier, JLProtocol::JobEvent.new("status", job_id, status: "failed", error: "boom"), 9_i64)
    job = Hotdish::Jobs.find(job_id).not_nil!
    job.finished_at.should eq(1_000_i64)
    job.log.should_not contain("says this job")
  end

  it "keeps an older agent's log text only when none of its lines came through live" do
    host_id = SpecSupport.add_remote_host("rack")
    quiet = JobLogsSpec.job(host_id)
    chatty = JobLogsSpec.job(host_id)
    applier = Hotdish::Remote::EventApplier.new(host_id, "rack")
    JobLogsSpec.apply(applier, JLProtocol::JobEvent.new("log", chatty, line: "live line"))
    JobLogsSpec.apply(applier, JLProtocol::JobEvent.new("status", quiet, status: "succeeded", log: "10:00:00 a\n10:00:01 b\n"), 1_i64)
    JobLogsSpec.apply(applier, JLProtocol::JobEvent.new("status", chatty, status: "succeeded", log: "10:00:00 live line\n10:00:01 more\n"), 2_i64)
    JobLogsSpec.texts(quiet).should eq(["10:00:00 a", "10:00:01 b"])
    JobLogsSpec.texts(chatty).should eq(["live line"])
  end

  it "shows a backup the agent started on its own as running, with its log, until it finishes" do
    host_id = SpecSupport.add_remote_host("rack")
    SpecSupport.add_vm(host_id, "web01")
    seen = [] of Int64
    Hotdish::Remote::Hooks.agent_job = ->(_host_id : Int64, job_row : Int64, _event : JLProtocol::JobEvent) { seen << job_row; nil }
    applier = Hotdish::Remote::EventApplier.new(host_id, "rack")
    started = Time.utc.to_unix - 120
    JobLogsSpec.apply(applier, JLProtocol::JobEvent.new("start", nil, kind: "backup", vm_name: "web01", ref: "a1", started_at: started), 1_i64)
    job = Hotdish::Jobs.list(1, host_id: host_id).first
    job.status.should eq("running")
    job.created_at.should eq(started)
    job.vm_name.should eq("web01")
    JobLogsSpec.apply(applier, JLProtocol::JobEvent.new("log", nil, line: "uploading", ref: "a1", seq: 2_i64, at_ms: started * 1000 + 5000))
    JobLogsSpec.apply(applier, JLProtocol::JobEvent.new("progress", nil, progress: Hotdish::Jobs::Progress.new("upload", 50.0), ref: "a1"))
    JobLogsSpec.texts(job.id).should eq(["uploading"])
    Hotdish::Jobs.find(job.id).not_nil!.percent.should eq(50.0)
    lines = [JLProtocol::LogLine.new(1_i64, started * 1000, "backing up web01"), JLProtocol::LogLine.new(2_i64, started * 1000 + 5000, "uploading")]
    finish = JLProtocol::JobEvent.new("status", nil, status: "succeeded", kind: "backup", vm_name: "web01", ref: "a1", started_at: started, finished_at: started + 60, lines: lines, result: JSON.parse(%({"size_bytes":5})))
    JobLogsSpec.apply(applier, finish, 2_i64)
    JobLogsSpec.apply(applier, finish, 3_i64)
    done = Hotdish::Jobs.find(job.id).not_nil!
    done.status.should eq("succeeded")
    done.finished_at.should eq(started + 60)
    JobLogsSpec.texts(job.id).should eq(["backing up web01", "uploading"])
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM jobs WHERE host_id = ?", host_id, as: Int64).should eq(1)
    seen.should eq([job.id])
  ensure
    Hotdish::Remote::Hooks.agent_job = ->(_host_id : Int64, _job_row : Int64, _event : JLProtocol::JobEvent) { }
  end

  it "leaves a backup the agent is still running alone when the panel restarts" do
    host_id = SpecSupport.add_remote_host("rack")
    applier = Hotdish::Remote::EventApplier.new(host_id, "rack")
    JobLogsSpec.apply(applier, JLProtocol::JobEvent.new("start", nil, kind: "backup", ref: "a1", started_at: Time.utc.to_unix - 600), 1_i64)
    panel_job = JobLogsSpec.job(host_id)
    Hotdish::Jobs.orphaned.map(&.id).should eq([panel_job])
  end

  it "drops a job kind agents can't start" do
    host_id = SpecSupport.add_remote_host("rack")
    applier = Hotdish::Remote::EventApplier.new(host_id, "rack")
    JobLogsSpec.apply(applier, JLProtocol::JobEvent.new("start", nil, kind: "rm_rf", ref: "x"), 1_i64)
    JobLogsSpec.apply(applier, JLProtocol::JobEvent.new("log", nil, line: "nope", ref: "x"))
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM jobs WHERE host_id = ?", host_id, as: Int64).should eq(0)
  end

  it "doesn't let a host write into another host's job" do
    host_id = SpecSupport.add_remote_host("rack")
    other = SpecSupport.add_remote_host("other")
    job_id = JobLogsSpec.job(host_id)
    applier = Hotdish::Remote::EventApplier.new(other, "other")
    JobLogsSpec.apply(applier, JLProtocol::JobEvent.new("log", job_id, line: "sneaky", ref: "r", seq: 1_i64))
    JobLogsSpec.apply(applier, JLProtocol::JobEvent.new("status", job_id, status: "failed", ref: "r", lines: JobLogsSpec.entries("sneaky")), 1_i64)
    JobLogsSpec.texts(job_id).should be_empty
    Hotdish::Jobs.find(job_id).not_nil!.status.should eq("running")
  end
end

describe Hotdish::Remote::Agent::JobReporter do
  it "numbers and times each line and sends it live with the step's ref" do
    live = [] of JLProtocol::JobEvent
    reporter = Hotdish::Remote::Agent::JobReporter.new(4_i64, "provision", "web01", ->(event : JLProtocol::JobEvent) { live << event; nil }, ->(_event : JLProtocol::JobEvent) { })
    reporter.log("one")
    reporter.log("two")
    live.map(&.seq).should eq([1_i64, 2_i64])
    live.map(&.ref).uniq.should eq([reporter.ref])
    live.all?(&.at_ms).should be_true
    reporter.entries.map(&.line).should eq(["one", "two"])
  end

  it "sends the numbered lines with its result" do
    persisted = [] of JLProtocol::JobEvent
    reporter = Hotdish::Remote::Agent::JobReporter.new(4_i64, "provision", "web01", ->(_event : JLProtocol::JobEvent) { }, ->(event : JLProtocol::JobEvent) { persisted << event; nil })
    reporter.log("one")
    reporter.finish("succeeded")
    persisted.last.lines.not_nil!.map(&.seq).should eq([1_i64])
    persisted.last.log.not_nil!.should contain(" one\n")
  end

  it "keeps only the end of a long log but keeps counting" do
    reporter = Hotdish::Remote::Agent::JobReporter.new(4_i64, "provision", "web01", ->(_event : JLProtocol::JobEvent) { }, ->(_event : JLProtocol::JobEvent) { })
    line = "x" * 1023
    300.times { reporter.log(line) }
    reporter.entries.size.should eq(256)
    reporter.entries.first.seq.should eq(45_i64)
  end

  it "announces a job it started on its own once, then sends its lines live" do
    live = [] of JLProtocol::JobEvent
    persisted = [] of JLProtocol::JobEvent
    reporter = Hotdish::Remote::Agent::JobReporter.new(nil, "backup", "web01", ->(event : JLProtocol::JobEvent) { live << event; nil }, ->(event : JLProtocol::JobEvent) { persisted << event; nil })
    reporter.log("before")
    live.should be_empty
    reporter.announce
    reporter.announce
    persisted.map(&.op).should eq(["start"])
    persisted.first.ref.should eq(reporter.ref)
    reporter.log("after")
    live.map(&.line).should eq(["after"])
  end
end

describe Hotdish::Backups::AgentScheduler do
  it "tells the panel a backup failed when the agent stopped in the middle of it" do
    database = SpecSupport.agent_database
    runs = {"web01" => [Hotdish::Backups::AgentScheduler::StoredRun.new(1_000_i64, nil, "running", "abc123")]}
    Hotdish::Remote::Agent::State.set(database, Hotdish::Backups::AgentScheduler::RUNS_KEY, runs.to_json)
    persisted = [] of JLProtocol::JobEvent
    reporters = ->(kind : String, vm_name : String?) { Hotdish::Remote::Agent::JobReporter.new(nil, kind, vm_name, ->(_event : JLProtocol::JobEvent) { }, ->(event : JLProtocol::JobEvent) { persisted << event; nil }) }
    scheduler = Hotdish::Backups::AgentScheduler.new(database, -> : Hotdish::Remote::AgentConfig? { nil }, -> { true }, -> { 0_i64 }, reporters)
    scheduler.recover
    persisted.size.should eq(1)
    event = persisted.first
    {event.op, event.status, event.ref, event.vm_name, event.started_at}.should eq({"status", "failed", "abc123", "web01", 1_000_i64})
    event.lines.not_nil!.map(&.line).should eq(["the agent stopped in the middle of this backup, so it didn't finish"])
  end
end
