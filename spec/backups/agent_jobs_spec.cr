require "../spec_helper"
require "../../src/hotdish/backups/service"
require "../../src/hotdish/backups/agent_jobs"
require "./support/stubs"

alias AgentProtocol = Hotdish::Remote::Protocol

private def setup_hosts : {Int64, Int64}
  BackupSpecSupport.reset
  BackupSpecSupport.configure_s3
  Hotdish::Backups::AgentJobs.install
  rack = Hotdish.db.writer.exec("INSERT INTO hosts (name, kind) VALUES ('rack', 'remote')").last_insert_id
  shelf = Hotdish.db.writer.exec("INSERT INTO hosts (name, kind) VALUES ('shelf', 'remote')").last_insert_id
  {rack, shelf}
end

private def prefix_for(vm : String, id : Int64 = 9_i64, base : String = "hotdish", stamp : String = "20261201T030405Z") : String
  "#{base}/#{vm}/#{stamp}-#{id}/"
end

private def result_for(prefix : String, sha : String = "a" * 64, size : Int64 = 1000_i64) : Hotdish::HostTypes::BackupResult
  manifest = Hotdish::Backups::Manifest.new(1, "x", "web01", "2026-12-01T03:04:05Z", nil, nil, nil, "disk.qcow2.zst.age", size, sha, 4096_i64, 2048_i64, "zstd", "age", "age1", {} of String => String)
  Hotdish::HostTypes::BackupResult.new(prefix, size, sha, 1500_i64, manifest.to_text)
end

private def event_for(result : Hotdish::HostTypes::BackupResult?, status : String = "succeeded", kind : String = "backup", vm : String = "web01", error : String? = nil, ref : String = "r1") : AgentProtocol::JobEvent
  AgentProtocol::JobEvent.new("status", nil, status: status, error: error, kind: kind, vm_name: vm, ref: ref, result: result.try { |value| JSON.parse(value.to_json) }, started_at: Time.utc.to_unix - 60, finished_at: Time.utc.to_unix - 10)
end

private def agent_job(host_id : Int64, vm_id : Int64?, vm_name : String?, kind : String = "backup", ref : String = "r1") : Int64
  Hotdish.db.writer.exec("INSERT INTO jobs (host_id, vm_id, vm_name, kind, status, params, command_id, actor) VALUES (?, ?, ?, ?, 'succeeded', '{}', ?, 'agent:rack')", host_id, vm_id, vm_name, kind, "agent:#{host_id}:#{ref}").last_insert_id
end

private def rows(vm_id : Int64) : Array(Hotdish::Backups::Backup)
  Hotdish::Backups::Store.backups_for(vm_id, 50, true)
end

describe Hotdish::Backups::AgentJobs do
  it "records a backup the agent made for its own vm like a panel backup" do
    rack, _ = setup_hosts
    vm_id = BackupSpecSupport.add_vm("web01", rack)
    job = agent_job(rack, vm_id, "web01")
    result = result_for(prefix_for("web01"))
    Hotdish::Remote::Hooks.agent_job.call(rack, job, event_for(result))
    list = rows(vm_id)
    list.size.should eq(1)
    row = list.first
    row.status.should eq("succeeded")
    row.kind.should eq("scheduled")
    row.host_id.should eq(rack)
    row.vm_name.should eq("web01")
    row.object_prefix.should eq(result.object_prefix)
    row.size_bytes.should eq(1000)
    row.sha256.should eq("a" * 64)
    row.duration_ms.should eq(1500)
    row.manifest.should eq(result.manifest)
    row.job_id.should eq(job)
    row.restorable?.should be_true
    Hotdish::Backups::Store.latest_success(vm_id).not_nil!.id.should eq(row.id)
    BackupSpecSupport.fired("backup_failed").should be_empty
    subject = Hotdish::Jobs.find(job).not_nil!.subject
    subject.type.should eq("backup")
    subject.id.should eq(row.id)
  end

  it "uses the host's own s3 prefix when it has custom credentials" do
    rack, _ = setup_hosts
    secret = Hotdish.secret_box
    Hotdish.db.writer.exec("UPDATE hosts SET s3_access_key = ?, s3_secret_key = ?, s3_prefix = 'rack-bucket' WHERE id = ?", secret.encrypt("a"), secret.encrypt("b"), rack)
    vm_id = BackupSpecSupport.add_vm("web01", rack)
    Hotdish::Backups::AgentJobs.record(rack, agent_job(rack, vm_id, "web01", ref: "a"), event_for(result_for(prefix_for("web01", base: "hotdish"))))
    rows(vm_id).first.status.should eq("failed")
    Hotdish::Backups::AgentJobs.record(rack, agent_job(rack, vm_id, "web01", ref: "b"), event_for(result_for(prefix_for("web01", 10_i64, base: "rack-bucket"))))
    rows(vm_id).count(&.status.==("succeeded")).should eq(1)
  end

  it "refuses a result from another host's job or a vm that isn't on the sending host" do
    rack, shelf = setup_hosts
    vm_id = BackupSpecSupport.add_vm("web01", rack)
    job = agent_job(rack, vm_id, "web01")
    Hotdish::Backups::AgentJobs.record(shelf, job, event_for(result_for(prefix_for("web01"))))
    rows(vm_id).should be_empty
    foreign = agent_job(shelf, nil, nil, ref: "x")
    Hotdish::Backups::AgentJobs.record(shelf, foreign, event_for(result_for(prefix_for("web01", 11_i64))))
    rows(vm_id).should be_empty
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM backups", as: Int64).should eq(0)
  end

  it "ignores a job the panel didn't insert for an agent" do
    rack, _ = setup_hosts
    vm_id = BackupSpecSupport.add_vm("web01", rack)
    job = Hotdish.db.writer.exec("INSERT INTO jobs (host_id, vm_id, vm_name, kind, status, params, actor) VALUES (?, ?, 'web01', 'backup', 'succeeded', '{}', 'josh')", rack, vm_id).last_insert_id
    Hotdish::Backups::AgentJobs.record(rack, job, event_for(result_for(prefix_for("web01"))))
    rows(vm_id).should be_empty
  end

  it "records a duplicate report once" do
    rack, _ = setup_hosts
    vm_id = BackupSpecSupport.add_vm("web01", rack)
    job = agent_job(rack, vm_id, "web01")
    event = event_for(result_for(prefix_for("web01")))
    Hotdish::Backups::AgentJobs.record(rack, job, event)
    Hotdish::Backups::AgentJobs.record(rack, job, event)
    other = agent_job(rack, vm_id, "web01", ref: "r2")
    Hotdish::Backups::AgentJobs.record(rack, other, event)
    rows(vm_id).size.should eq(1)
  end

  it "refuses prefixes that don't belong to the vm" do
    rack, _ = setup_hosts
    vm_id = BackupSpecSupport.add_vm("web01", rack)
    BackupSpecSupport.add_vm("web02", rack)
    bad = [
      "hotdish/web01/../web02/20261201T030405Z-9/",
      "hotdish/web02/20261201T030405Z-9/",
      "other/web01/20261201T030405Z-9/",
      "hotdish/web01/not-a-stamp/",
      "hotdish/web01/20261201T030405Z-9",
      "hotdish/web01/extra/20261201T030405Z-9/",
      "",
    ]
    bad.each_with_index do |prefix, index|
      Hotdish::Backups::AgentJobs.record(rack, agent_job(rack, vm_id, "web01", ref: "bad#{index}"), event_for(result_for(prefix)))
    end
    rows(vm_id).none?(&.status.==("succeeded")).should be_true
    rows(vm_id).size.should eq(bad.size)
    rows(vm_id).all?(&.object_prefix.empty?).should be_true
    BackupSpecSupport.fired("backup_failed").map { |alert| {alert.subject, alert.status} }.should eq([{"vm:web01", "firing"}])
  end

  it "refuses a result whose checksum, size or manifest don't agree" do
    rack, _ = setup_hosts
    vm_id = BackupSpecSupport.add_vm("web01", rack)
    good = result_for(prefix_for("web01"))
    broken = [
      Hotdish::HostTypes::BackupResult.new(good.object_prefix, good.size_bytes, "zz", good.duration_ms, good.manifest),
      Hotdish::HostTypes::BackupResult.new(good.object_prefix, 0_i64, good.sha256, good.duration_ms, good.manifest),
      Hotdish::HostTypes::BackupResult.new(good.object_prefix, good.size_bytes + 1, good.sha256, good.duration_ms, good.manifest),
      Hotdish::HostTypes::BackupResult.new(good.object_prefix, good.size_bytes, good.sha256, good.duration_ms, "{nope"),
    ]
    broken.each_with_index do |result, index|
      Hotdish::Backups::AgentJobs.record(rack, agent_job(rack, vm_id, "web01", ref: "m#{index}"), event_for(result))
    end
    rows(vm_id).none?(&.status.==("succeeded")).should be_true
  end

  it "records a failed agent backup and alerts" do
    rack, _ = setup_hosts
    vm_id = BackupSpecSupport.add_vm("web01", rack)
    job = agent_job(rack, vm_id, "web01")
    event = event_for(nil, "failed", error: "disk is gone")
    Hotdish::Backups::AgentJobs.record(rack, job, event)
    Hotdish::Backups::AgentJobs.record(rack, job, event)
    row = rows(vm_id).first
    rows(vm_id).size.should eq(1)
    row.status.should eq("failed")
    row.error.should eq("disk is gone")
    row.object_prefix.should eq("")
    BackupSpecSupport.fired("backup_failed").size.should eq(1)
  end

  it "resolves the failure alert after a good backup" do
    rack, _ = setup_hosts
    vm_id = BackupSpecSupport.add_vm("web01", rack)
    Hotdish::Monitoring::Alerts.fire("backup_failed", "vm:web01", "the last backup failed", rack)
    Hotdish::Backups::AgentJobs.record(rack, agent_job(rack, vm_id, "web01", ref: "a"), event_for(result_for(prefix_for("web01"))))
    BackupSpecSupport.resolved?("backup_failed", "vm:web01").should be_true
  end

  it "applies a late result to a backup the panel gave up on" do
    rack, _ = setup_hosts
    vm_id = BackupSpecSupport.add_vm("web01", rack)
    prefix = prefix_for("web01", 5_i64)
    job = Hotdish.db.writer.exec("INSERT INTO jobs (host_id, vm_id, vm_name, kind, status, params, actor, source_ip) VALUES (?, ?, 'web01', 'backup', 'failed', '{}', 'josh', '203.0.113.9')", rack, vm_id).last_insert_id
    backup_id = Hotdish::Backups::Store.insert_backup(rack, vm_id, "web01", "manual", prefix)
    Hotdish::Backups::Store.attach_job(backup_id, job)
    Hotdish::Backups::Store.fail_backup(backup_id, "failed", "the agent went quiet")
    Hotdish::Backups::AgentJobs.record(rack, job, event_for(result_for(prefix_for("web01", 6_i64))))
    Hotdish::Backups::Store.backup(backup_id).not_nil!.status.should eq("failed")
    Hotdish::Backups::AgentJobs.record(rack, job, event_for(result_for(prefix)))
    row = Hotdish::Backups::Store.backup(backup_id).not_nil!
    row.status.should eq("succeeded")
    row.sha256.should eq("a" * 64)
    row.error.should be_nil
    row.kind.should eq("manual")
    rows(vm_id).size.should eq(1)
    complete = Hotdish.db.reader.query_one("SELECT actor, source_ip FROM audit_log WHERE action = 'backup.complete'", as: {String, String?})
    complete.should eq({"josh", "203.0.113.9"})
  end

  it "leaves a backup the panel already finished alone" do
    rack, _ = setup_hosts
    vm_id = BackupSpecSupport.add_vm("web01", rack)
    prefix = prefix_for("web01", 5_i64)
    job = Hotdish.db.writer.exec("INSERT INTO jobs (host_id, vm_id, vm_name, kind, status, params, actor) VALUES (?, ?, 'web01', 'backup', 'succeeded', '{}', 'josh')", rack, vm_id).last_insert_id
    backup_id = Hotdish::Backups::Store.insert_backup(rack, vm_id, "web01", "manual", prefix)
    Hotdish::Backups::Store.attach_job(backup_id, job)
    Hotdish::Backups::Store.succeed_backup(backup_id, result_for(prefix, "b" * 64, 777_i64))
    Hotdish::Backups::AgentJobs.record(rack, job, event_for(result_for(prefix)))
    Hotdish::Backups::Store.backup(backup_id).not_nil!.sha256.should eq("b" * 64)
  end

  it "marks backups pruned when the agent reports a prune" do
    rack, _ = setup_hosts
    vm_id = BackupSpecSupport.add_vm("web01", rack)
    Hotdish::Backups::AgentJobs.record(rack, agent_job(rack, vm_id, "web01", ref: "a"), event_for(result_for(prefix_for("web01", 1_i64, stamp: "20261101T030405Z"))))
    Hotdish::Backups::AgentJobs.record(rack, agent_job(rack, vm_id, "web01", ref: "b"), event_for(result_for(prefix_for("web01", 2_i64, stamp: "20261102T030405Z"))))
    prune = agent_job(rack, vm_id, "web01", "prune", "p1")
    list = %({"pruned":["#{prefix_for("web01", 1_i64, stamp: "20261101T030405Z")}","other/web01/20261102T030405Z-2/","../x/"]})
    event = AgentProtocol::JobEvent.new("status", nil, status: "succeeded", kind: "prune", vm_name: "web01", ref: "p1", result: JSON.parse(list))
    Hotdish::Backups::AgentJobs.record(rack, prune, event)
    statuses = rows(vm_id).map(&.status).sort!
    statuses.should eq(["pruned", "succeeded"])
  end

  it "records an agent drill" do
    rack, _ = setup_hosts
    vm_id = BackupSpecSupport.add_vm("web01", rack)
    Hotdish::Backups::AgentJobs.record(rack, agent_job(rack, vm_id, "web01", ref: "a"), event_for(result_for(prefix_for("web01"))))
    drill = agent_job(rack, vm_id, "web01", "drill", "d1")
    event = AgentProtocol::JobEvent.new("status", nil, status: "succeeded", kind: "drill", vm_name: "web01", ref: "d1", result: JSON.parse(%({"object_prefix":"#{prefix_for("web01")}"})), started_at: Time.utc.to_unix - 30, finished_at: Time.utc.to_unix - 10)
    Hotdish::Backups::AgentJobs.record(rack, drill, event)
    Hotdish::Backups::AgentJobs.record(rack, drill, event)
    drills = Hotdish::Backups::Store.drills(vm_id)
    drills.size.should eq(1)
    drills.first.status.should eq("passed")
    drills.first.backup_id.should eq(rows(vm_id).first.id)
  end

  it "clears the alerts when a drill the panel gave up on passes" do
    rack, _ = setup_hosts
    vm_id = BackupSpecSupport.add_vm("web01", rack)
    job = Hotdish.db.writer.exec("INSERT INTO jobs (host_id, vm_id, vm_name, kind, status, params, actor) VALUES (?, ?, 'web01', 'drill', 'failed', '{}', 'josh')", rack, vm_id).last_insert_id
    drill_id = Hotdish::Backups::Store.insert_drill(vm_id, nil)
    Hotdish::Backups::Store.attach_drill_job(drill_id, job)
    Hotdish::Backups::Store.finish_drill(drill_id, "failed", "the agent went quiet")
    {"drill_failed", "drill_overdue"}.each { |rule| Hotdish::Monitoring::Alerts.fire(rule, "vm:web01", "x", rack) }
    event = AgentProtocol::JobEvent.new("status", nil, status: "succeeded", kind: "drill", vm_name: "web01", ref: "d1", result: JSON.parse("{}"))
    Hotdish::Backups::AgentJobs.record(rack, job, event)
    Hotdish::Backups::Store.drills(vm_id).first.status.should eq("passed")
    BackupSpecSupport.resolved?("drill_failed", "vm:web01").should be_true
    BackupSpecSupport.resolved?("drill_overdue", "vm:web01").should be_true
    Hotdish.db.reader.query_one("SELECT actor FROM audit_log WHERE action = 'backup.drill_result'", as: String).should eq("josh")
  end

  it "ignores database backups from an agent" do
    rack, _ = setup_hosts
    vm_id = BackupSpecSupport.add_vm("web01", rack)
    job = agent_job(rack, vm_id, "web01", "db_backup", "db")
    Hotdish::Backups::AgentJobs.record(rack, job, event_for(result_for(prefix_for("web01")), kind: "db_backup"))
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM backups", as: Int64).should eq(0)
  end

  it "links an incremental the agent took on its own to the backup it builds on" do
    rack, _ = setup_hosts
    vm_id = BackupSpecSupport.add_vm("web01", rack)
    first_prefix = prefix_for("web01", 1_i64)
    full = Hotdish::Backups::Manifest.new(1, "x", "web01", "2026-12-01T03:04:05Z", nil, nil, nil, "disk.qcow2.zst.age", 1000_i64, "a" * 64, 4096_i64, 2048_i64, "zstd", "age", "age1", {} of String => String, false, "hotdish-20261201T030405Z-1")
    Hotdish::Remote::Hooks.agent_job.call(rack, agent_job(rack, vm_id, "web01", ref: "r1"), event_for(Hotdish::HostTypes::BackupResult.new(first_prefix, 1000_i64, "a" * 64, 10_i64, full.to_text), ref: "r1"))
    second_prefix = prefix_for("web01", 2_i64, stamp: "20261202T030405Z")
    changes = Hotdish::Backups::Manifest.new(2, "x", "web01", "2026-12-02T03:04:05Z", nil, nil, nil, "disk.qcow2.zst.age", 50_i64, "b" * 64, 4096_i64, 100_i64, "zstd", "age", "age1", {} of String => String, true, "hotdish-20261202T030405Z-2", first_prefix, "hotdish-20261201T030405Z-1", [full.piece(first_prefix)])
    Hotdish::Remote::Hooks.agent_job.call(rack, agent_job(rack, vm_id, "web01", ref: "r2"), event_for(Hotdish::HostTypes::BackupResult.new(second_prefix, 50_i64, "b" * 64, 10_i64, changes.to_text), ref: "r2"))
    list = rows(vm_id)
    list.size.should eq(2)
    latest = list.find { |row| row.object_prefix == second_prefix }.not_nil!
    latest.status.should eq("succeeded")
    latest.incremental.should be_true
    latest.parent_id.should eq(list.find { |row| row.object_prefix == first_prefix }.not_nil!.id)
  end

  it "keeps an agent incremental out of the restorable list when the panel doesn't have the backup it builds on" do
    rack, _ = setup_hosts
    vm_id = BackupSpecSupport.add_vm("web01", rack)
    missing = prefix_for("web01", 1_i64)
    piece = Hotdish::HostTypes::ChainPiece.new(missing, "a" * 64, 1000_i64, 4096_i64, 2048_i64)
    changes = Hotdish::Backups::Manifest.new(2, "x", "web01", "2026-12-02T03:04:05Z", nil, nil, nil, "disk.qcow2.zst.age", 50_i64, "b" * 64, 4096_i64, 100_i64, "zstd", "age", "age1", {} of String => String, true, "hotdish-20261202T030405Z-2", missing, "hotdish-20261201T030405Z-1", [piece])
    second_prefix = prefix_for("web01", 2_i64, stamp: "20261202T030405Z")
    Hotdish::Remote::Hooks.agent_job.call(rack, agent_job(rack, vm_id, "web01"), event_for(Hotdish::HostTypes::BackupResult.new(second_prefix, 50_i64, "b" * 64, 10_i64, changes.to_text)))
    row = rows(vm_id).first
    row.status.should eq("failed")
    row.error.not_nil!.should contain("can't be restored")
    BackupSpecSupport.fired("backup_failed").first.message.should contain("can't be restored")
  end
end
