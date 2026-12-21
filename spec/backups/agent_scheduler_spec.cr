require "../spec_helper"
require "../../src/hotdish/backups/service"
require "../../src/hotdish/backups/agent_jobs"
require "../../src/hotdish/backups/agent_scheduler"
require "./support/stubs"
require "./support/tools"

private def agent_database : Hotdish::Database
  database = Hotdish::Database.new(File.join(SpecSupport.tmpdir, "agent.db"))
  database.migrate!(Hotdish::AGENT_MIGRATIONS)
  database
end

private def agent_config(schedules : Array(Hotdish::Remote::AgentSchedule), s3 : Bool = true, recipient : String = "age1agent") : Hotdish::Remote::AgentConfig
  target = s3 ? Hotdish::HostTypes::S3Target.new("http://127.0.0.1:9", "us-east-1", "bkt", "hotdish", "AK", "SK", true) : nil
  Hotdish::Remote::AgentConfig.new(schedules, target, recipient, [] of Hotdish::Remote::AgentChannel, nil, nil, [] of Hotdish::Remote::AgentRule, [Hotdish::Remote::AgentHostRef.new(2_i64, "rack")], 1, 6)
end

private def daily(vm : String = "web01", hour : Int32 = 3) : Hotdish::Remote::AgentSchedule
  Hotdish::Remote::AgentSchedule.new(vm, "daily", hour, 0, 7, 4, 30)
end

private def weekly(vm : String = "web01") : Hotdish::Remote::AgentSchedule
  Hotdish::Remote::AgentSchedule.new(vm, "weekly", 3, 1, 7, 4, 30)
end

private class Rig
  getter events = [] of Hotdish::Remote::Protocol::JobEvent
  getter starts = [] of Hotdish::Remote::Protocol::JobEvent
  getter requests = [] of Hotdish::HostTypes::BackupRequest
  property config : Hotdish::Remote::AgentConfig?
  property connected : Bool = false
  property last_connected : Int64
  property fail_with : String? = nil
  @scheduler : Hotdish::Backups::AgentScheduler? = nil

  def initialize(@config : Hotdish::Remote::AgentConfig?, @last_connected : Int64)
  end

  def scheduler : Hotdish::Backups::AgentScheduler
    @scheduler ||= build
  end

  private def build : Hotdish::Backups::AgentScheduler
    rig = self
    scheduler = Hotdish::Backups::AgentScheduler.new(
      agent_database,
      -> : Hotdish::Remote::AgentConfig? { rig.config },
      -> { rig.connected },
      -> { rig.last_connected },
      ->(kind : String, vm_name : String?) { Hotdish::Remote::Agent::JobReporter.new(nil, kind, vm_name, ->(_event : Hotdish::Remote::Protocol::JobEvent) { }, ->(event : Hotdish::Remote::Protocol::JobEvent) { event.op == "start" ? rig.starts << event : rig.events << event; nil }) })
    scheduler.runner = ->(request : Hotdish::HostTypes::BackupRequest, reporter : Hotdish::Jobs::Reporter) do
      rig.requests << request
      if message = rig.fail_with
        raise Hotdish::Backups::Error.new(message)
      end
      sha = "c" * 64
      manifest = Hotdish::Backups::Manifest.new(1, "x", request.vm_name, "2026-12-01T03:04:05Z", nil, nil, nil, "disk.qcow2.zst.age", 500_i64, sha, 4096_i64, 2048_i64, "zstd", "age", request.age_recipient, request.manifest_extra)
      Hotdish::HostTypes::BackupResult.new(request.object_prefix, 500_i64, sha, 900_i64, manifest.to_text)
    end
    scheduler
  end
end

private def at(hour : Int32, day : Int32 = 10) : Time
  Time.local(2026, 12, day, hour, 30, 0)
end

private class FakeClient
  class FakeWatch
    def connected? : Bool
      true
    end

    def last_connected : Int64
      0_i64
    end
  end

  class FakeConfigs
    def load : Hotdish::Remote::AgentConfig?
      nil
    end
  end

  getter emitted = [] of {String, String}

  def watch : FakeWatch
    FakeWatch.new
  end

  def configs : FakeConfigs
    FakeConfigs.new
  end

  def emit(kind : String, payload) : Int64
    @emitted << {kind, payload.to_json}
    1_i64
  end

  def emit_live(kind : String, payload) : Nil
  end
end

describe Hotdish::Backups::AgentScheduler do
  describe "due logic" do
    it "waits until the panel has been gone longer than one period" do
      schedule = Hotdish::Backups::AgentScheduler.to_schedule(daily)
      now = at(10)
      Hotdish::Backups::AgentScheduler.due?(schedule, now, 23.hours, [] of Hotdish::Backups::Due::Run).should be_false
      Hotdish::Backups::AgentScheduler.due?(schedule, now, 25.hours, [] of Hotdish::Backups::Due::Run).should be_true
      week = Hotdish::Backups::AgentScheduler.to_schedule(weekly)
      Hotdish::Backups::AgentScheduler.due?(week, now, 6.days, [] of Hotdish::Backups::Due::Run).should be_false
      Hotdish::Backups::AgentScheduler.due?(week, now, 8.days, [] of Hotdish::Backups::Due::Run).should be_true
    end

    it "never runs an off schedule and doesn't repeat a slot that already ran" do
      off = Hotdish::Backups::AgentScheduler.to_schedule(Hotdish::Remote::AgentSchedule.new("web01", "off", 3, 0, 7, 4, 30))
      Hotdish::Backups::AgentScheduler.due?(off, at(10), 10.days, [] of Hotdish::Backups::Due::Run).should be_false
      schedule = Hotdish::Backups::AgentScheduler.to_schedule(daily)
      slot = Hotdish::Backups::Due.latest_slot(schedule, at(10)).not_nil!.to_unix
      ran = [Hotdish::Backups::Due::Run.new(slot + 60, slot + 600, "succeeded")]
      Hotdish::Backups::AgentScheduler.due?(schedule, at(10), 10.days, ran).should be_false
    end
  end

  describe "tick" do
    it "does nothing while the panel is reachable" do
      rig = Rig.new(agent_config([daily]), Time.utc.to_unix - 5 * 86_400)
      rig.connected = true
      rig.scheduler.tick(at(10)).should eq(0)
      rig.requests.should be_empty
      rig.events.should be_empty
    end

    it "does nothing when the panel went quiet for less than a period" do
      now = at(10)
      rig = Rig.new(agent_config([daily]), now.to_unix - 3600)
      rig.scheduler.tick(now).should eq(0)
      rig.requests.should be_empty
    end

    it "runs once when the panel has been gone past the period" do
      now = at(10)
      rig = Rig.new(agent_config([daily]), now.to_unix - 2 * 86_400)
      rig.scheduler.tick(now).should eq(1)
      rig.scheduler.tick(now + 1.minute).should eq(0)
      rig.scheduler.tick(now + 5.hours).should eq(0)
      rig.requests.size.should eq(1)
      request = rig.requests.first
      request.vm_name.should eq("web01")
      request.age_recipient.should eq("age1agent")
      request.s3.as(Hotdish::HostTypes::S3Target).bucket.should eq("bkt")
      Hotdish::Backups::Naming.valid_prefix?(request.object_prefix).should be_true
      request.object_prefix.should match(/\Ahotdish\/web01\/\d{8}T\d{6}Z-1\/\z/)
      rig.events.size.should eq(1)
      event = rig.events.first
      rig.starts.map(&.ref).should eq([event.ref])
      rig.starts.first.started_at.should eq(now.to_unix)
      event.op.should eq("status")
      event.status.should eq("succeeded")
      event.kind.should eq("backup")
      event.vm_name.should eq("web01")
      event.job_id.should be_nil
      event.result.not_nil!["object_prefix"].as_s.should eq(request.object_prefix)
    end

    it "builds on this server's last checkpoint when the panel allows incrementals" do
      BackupSpecSupport.use_paths
      now = at(10)
      piece = Hotdish::HostTypes::ChainPiece.new("hotdish/web01/20261130T030000Z-4/", "a" * 64, 10_i64, 4096_i64, 2048_i64)
      state = Hotdish::Backups::Checkpoints::State.new("web01", "hotdish-20261130T030000Z-4", piece.object_prefix, "/d", 4096_i64, now.to_unix - 86_400, [piece])
      Hotdish::Backups::Checkpoints.save(state)
      rig = Rig.new(agent_config([daily.copy_with(full_every_days: 7)]), now.to_unix - 2 * 86_400)
      rig.scheduler.tick(now).should eq(1)
      plan = rig.requests.first.chain.not_nil!
      plan.checkpoints.should be_true
      plan.parent.should eq(state.parent)
    end

    it "asks for no checkpoints from a panel config that doesn't mention incrementals" do
      BackupSpecSupport.use_paths
      now = at(10)
      config = Hotdish::Remote::AgentConfig.from_json(agent_config([daily]).to_json.gsub(%("full_every_days":0,), ""))
      config.schedules.first.full_every_days.should eq(0)
      rig = Rig.new(config, now.to_unix - 2 * 86_400)
      rig.scheduler.tick(now).should eq(1)
      rig.requests.first.chain.should eq(Hotdish::HostTypes::ChainPlan.new(false))
    end

    it "runs again in the next slot and keeps numbering prefixes" do
      now = at(10)
      rig = Rig.new(agent_config([daily]), now.to_unix - 2 * 86_400)
      rig.scheduler.tick(now)
      rig.scheduler.tick(now + 1.day).should eq(1)
      rig.requests.map(&.object_prefix).uniq!.size.should eq(2)
    end

    it "runs each due vm and skips ones that are off" do
      now = at(10)
      off = Hotdish::Remote::AgentSchedule.new("web03", "off", 3, 0, 7, 4, 30)
      rig = Rig.new(agent_config([daily("web01"), daily("web02"), off]), now.to_unix - 2 * 86_400)
      rig.scheduler.tick(now).should eq(2)
      rig.requests.map(&.vm_name).should eq(["web01", "web02"])
    end

    it "runs at most the panel's heavy job limit at once" do
      now = at(10)
      names = %w(web01 web02 web03 web04 web05)
      rig = Rig.new(agent_config(names.map { |name| daily(name) }).copy_with(heavy_per_host: 2), now.to_unix - 2 * 86_400)
      busy = 0
      peak = 0
      started = [] of String
      rig.scheduler.runner = ->(request : Hotdish::HostTypes::BackupRequest, _reporter : Hotdish::Jobs::Reporter) do
        busy += 1
        peak = {peak, busy}.max
        started << request.vm_name
        sleep 20.milliseconds
        busy -= 1
        sha = "c" * 64
        manifest = Hotdish::Backups::Manifest.new(1, "x", request.vm_name, "2026-12-01T03:04:05Z", nil, nil, nil, "disk.qcow2.zst.age", 500_i64, sha, 4096_i64, 2048_i64, "zstd", "age", request.age_recipient, request.manifest_extra)
        Hotdish::HostTypes::BackupResult.new(request.object_prefix, 500_i64, sha, 900_i64, manifest.to_text)
      end
      rig.scheduler.tick(now).should eq(5)
      peak.should eq(2)
      started.sort.should eq(names)
      rig.events.map(&.status).should eq(["succeeded"] * 5)
      rig.scheduler.tick(now + 1.minute).should eq(0)
    end

    it "reports a failure and waits before retrying" do
      now = at(10)
      rig = Rig.new(agent_config([daily]), now.to_unix - 2 * 86_400)
      rig.fail_with = "disk is gone"
      rig.scheduler.tick(now).should eq(1)
      rig.events.first.status.should eq("failed")
      rig.events.first.error.should eq("disk is gone")
      rig.scheduler.tick(now + 5.minutes).should eq(0)
      rig.scheduler.tick(now + 31.minutes).should eq(1)
      rig.events.size.should eq(2)
    end

    it "needs a config with s3 and a recipient" do
      now = at(10)
      gone = now.to_unix - 2 * 86_400
      Rig.new(nil, gone).scheduler.tick(now).should eq(0)
      Rig.new(agent_config([daily], s3: false), gone).scheduler.tick(now).should eq(0)
      Rig.new(agent_config([daily], recipient: ""), gone).scheduler.tick(now).should eq(0)
    end

    it "turns a run that was interrupted by a restart into a failed one" do
      now = Time.local
      schedule = daily(hour: (now.hour + 23) % 24)
      database = agent_database
      slot = Hotdish::Backups::Due.latest_slot(Hotdish::Backups::AgentScheduler.to_schedule(schedule), now).not_nil!.to_unix
      Hotdish::Remote::Agent::State.set(database, Hotdish::Backups::AgentScheduler::RUNS_KEY, %({"web01":[{"started_at":#{slot + 60},"finished_at":null,"status":"running"}]}))
      started = 0
      scheduler = Hotdish::Backups::AgentScheduler.new(database, -> : Hotdish::Remote::AgentConfig? { agent_config([schedule]) }, -> { false }, -> { now.to_unix - 2 * 86_400 }, ->(kind : String, vm_name : String?) { Hotdish::Remote::Agent::JobReporter.new(nil, kind, vm_name, ->(_event : Hotdish::Remote::Protocol::JobEvent) { }, ->(event : Hotdish::Remote::Protocol::JobEvent) { started += 1 if event.op == "status"; nil }) })
      scheduler.runner = ->(request : Hotdish::HostTypes::BackupRequest, _reporter : Hotdish::Jobs::Reporter) { raise Hotdish::Backups::Error.new("not here") }
      scheduler.tick(now + 1.minute).should eq(0)
      scheduler.recover
      scheduler.tick(now + 20.minutes).should eq(0)
      scheduler.tick(now + 40.minutes).should eq(1)
      started.should eq(1)
    end

    it "hands the panel a result it records like a panel backup" do
      BackupSpecSupport.reset
      BackupSpecSupport.configure_s3
      rack = Hotdish.db.writer.exec("INSERT INTO hosts (name, kind) VALUES ('rack', 'remote')").last_insert_id
      vm_id = BackupSpecSupport.add_vm("web01", rack)
      now = at(10)
      rig = Rig.new(agent_config([daily]), now.to_unix - 2 * 86_400)
      rig.scheduler.tick(now)
      event = rig.events.first
      job = Hotdish.db.writer.exec("INSERT INTO jobs (host_id, vm_id, vm_name, kind, status, params, command_id, actor) VALUES (?, ?, 'web01', 'backup', 'succeeded', '{}', ?, 'agent:rack')", rack, vm_id, "agent:#{rack}:#{event.ref}").last_insert_id
      Hotdish::Backups::AgentJobs.record(rack, job, event)
      row = Hotdish::Backups::Store.latest_success(vm_id).not_nil!
      row.object_prefix.should eq(rig.requests.first.object_prefix)
      row.kind.should eq("scheduled")
    end
  end

  describe "start" do
    it "routes the thaw alert through an agent alert event" do
      client = FakeClient.new
      Hotdish::Backups::AgentScheduler.start(agent_database, client)
      Hotdish::Backups::Hooks.alert.call("backup_failed", "vm:web01", "couldn't thaw web01")
      client.emitted.size.should eq(1)
      client.emitted.first[0].should eq("alert")
      JSON.parse(client.emitted.first[1])["rule_key"].as_s.should eq("backup_failed")
      Hotdish::Backups::Hooks.alert = ->(rule_key : String, subject : String, message : String) { Hotdish::Monitoring::Alerts.fire(rule_key, subject, message) }
    end
  end
end

describe Hotdish::Remote::ConfigBuilder do
  it "sends a host its schedules, the age recipient and s3 in config sync" do
    BackupSpecSupport.reset
    BackupSpecSupport.configure_s3
    rack = Hotdish.db.writer.exec("INSERT INTO hosts (name, kind) VALUES ('rack', 'remote')").last_insert_id
    mine = BackupSpecSupport.add_vm("web01", rack)
    quiet = BackupSpecSupport.add_vm("web02", rack)
    elsewhere = BackupSpecSupport.add_vm("web03", 1_i64)
    Hotdish::Backups::Store.save_schedule(Hotdish::Backups::Schedule.new(mine, "weekly", 4, 2, 9, 3, 14))
    Hotdish::Backups::Store.save_schedule(Hotdish::Backups::Schedule.new(quiet, "off", 3, 0, 7, 4, 30))
    Hotdish::Backups::Store.save_schedule(Hotdish::Backups::Schedule.new(elsewhere, "daily", 3, 0, 7, 4, 30))
    config = Hotdish::Remote::ConfigBuilder.build(rack)
    config.schedules.size.should eq(1)
    entry = config.schedules.first
    entry.vm_name.should eq("web01")
    entry.frequency.should eq("weekly")
    entry.hour.should eq(4)
    entry.weekday.should eq(2)
    entry.keep_daily.should eq(9)
    entry.keep_weekly.should eq(3)
    entry.full_every_days.should eq(Hotdish::Settings.int("backup.full_every_days"))
    config.age_recipient.should eq(BackupSpecSupport::AGE_RECIPIENT)
    config.s3.not_nil!.bucket.should eq("bkt")
    config.s3.not_nil!.prefix.should eq("hotdish")
    Hotdish::Remote::AgentConfig.from_json(config.to_json).schedules.should eq(config.schedules)
  end

  it "includes vms that never got a schedule row, on the default schedule" do
    BackupSpecSupport.reset
    BackupSpecSupport.configure_s3
    rack = Hotdish.db.writer.exec("INSERT INTO hosts (name, kind) VALUES ('rack', 'remote')").last_insert_id
    BackupSpecSupport.add_vm("web01", rack)
    config = Hotdish::Remote::ConfigBuilder.build(rack)
    config.schedules.map(&.vm_name).should eq(["web01"])
    config.schedules.first.frequency.should eq(Hotdish::Backups::ScheduleDefaults.frequency)
  end

  it "still sends the rest of the config when the backup key can't be read" do
    BackupSpecSupport.reset
    BackupSpecSupport.configure_s3
    rack = Hotdish.db.writer.exec("INSERT INTO hosts (name, kind) VALUES ('rack', 'remote')").last_insert_id
    BackupSpecSupport.add_vm("web01", rack)
    File.delete(Hotdish::Keys.age_identity_path)
    config = Hotdish::Remote::ConfigBuilder.build(rack)
    config.age_recipient.should eq("")
    config.schedules.size.should eq(1)
  end

  it "sends the heavy job limit so a server that loses the panel keeps to it" do
    BackupSpecSupport.reset
    rack = Hotdish.db.writer.exec("INSERT INTO hosts (name, kind) VALUES ('rack', 'remote')").last_insert_id
    Hotdish::Remote::ConfigBuilder.build(rack).heavy_per_host.should eq(2)
    Hotdish::Settings.set("jobs.heavy_per_host", "3")
    config = Hotdish::Remote::ConfigBuilder.build(rack)
    config.heavy_per_host.should eq(3)
    Hotdish::Remote::AgentConfig.from_json(config.to_json).heavy_per_host.should eq(3)
    Hotdish::Remote::AgentConfig.from_json(%({"schedules":[],"age_recipient":"","channels":[],"rules":[],"hosts":[],"window_start_hour":1,"window_end_hour":6})).heavy_per_host.should eq(2)
  end
end
