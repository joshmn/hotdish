require "../spec_helper"
require "../../src/hotdish/backups/scheduler"
require "../../src/hotdish/backups/resume"
require "./support/fake_s3"
require "./support/stubs"
require "./support/tools"

private NOW = Time.local(2026, 12, 1, 10, 0, 0)

private def setup : BackupSpecSupport::StubHost
  BackupSpecSupport.reset
  host = BackupSpecSupport::StubHost.new(1_i64, "local")
  Hotdish::Hosts.register(host)
  BackupSpecSupport.configure_s3
  Hotdish::Settings.set("jobs.heavy_per_host", "1")
  host
end

private def actor : Hotdish::Audit::Actor
  Hotdish::Audit::Actor.new("josh", "127.0.0.1")
end

describe "backups waiting for a heavy job slot" do
  it "creates a waiting backup right away and starts it when the slot frees" do
    host = setup
    held = SpecSupport.hold_slots(1_i64)
    vm = Hotdish::VMs::Repo.find?(BackupSpecSupport.add_vm("web01")).not_nil!
    job_id = Hotdish::Backups::Service.backup_now(vm, actor)
    sleep 30.milliseconds
    Hotdish::Jobs.find(job_id).not_nil!.status.should eq("waiting")
    Hotdish::Jobs.find(job_id).not_nil!.log.should contain("waiting, 1st in line on local")
    host.backups.should be_empty
    expect_raises(Hotdish::Backups::Error, /already has a backup running or waiting/) { Hotdish::Backups::Service.backup_now(vm, actor) }
    SpecSupport.free_slots(held)
    BackupSpecSupport.wait_idle
    host.backups.map(&.vm_name).should eq(["web01"])
    Hotdish::Jobs.find(job_id).not_nil!.status.should eq("succeeded")
    Hotdish.db.reader.query_one("SELECT status FROM backups WHERE vm_id = ?", vm.id, as: String).should eq("succeeded")
  end

  it "doesn't start a second scheduled backup for a vm that has one waiting" do
    host = setup
    held = SpecSupport.hold_slots(1_i64)
    vm_id = BackupSpecSupport.add_vm("web01")
    Hotdish::Backups::Scheduler.run_schedules(NOW)
    sleep 30.milliseconds
    Hotdish::Backups::Scheduler.run_schedules(NOW + 1.minute)
    Hotdish::Backups::Scheduler.run_schedules(NOW + 45.minutes)
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM jobs WHERE kind = 'backup'", as: Int64).should eq(1)
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM backups WHERE vm_id = ?", vm_id, as: Int64).should eq(1)
    SpecSupport.free_slots(held)
    BackupSpecSupport.wait_idle
    host.backups.size.should eq(1)
  end

  it "doesn't call a backup overdue while it waits its turn" do
    setup
    held = SpecSupport.hold_slots(1_i64)
    vm = Hotdish::VMs::Repo.find?(BackupSpecSupport.add_vm("web01", created_at: 1_000_i64)).not_nil!
    Hotdish::Backups::Service.backup_now(vm, actor, "scheduled")
    sleep 30.milliseconds
    Hotdish::Backups::Scheduler.check_overdue(NOW)
    Hotdish::Monitoring::Alerts.fired("backup_overdue").should be_empty
    SpecSupport.free_slots(held)
    BackupSpecSupport.wait_idle
    Hotdish::Monitoring::Alerts.reset
    Hotdish::Backups::Scheduler.check_overdue(NOW)
    Hotdish::Monitoring::Alerts.fired("backup_overdue").should be_empty
  end

  it "doesn't start a drill on a server with no free slot" do
    setup
    held = SpecSupport.hold_slots(1_i64)
    vm_id = BackupSpecSupport.add_vm("web01")
    manifest = %({"version":1,"hotdish_version":"x","vm_name":"web01","created_at":"2026-01-01T00:00:00Z","ip":null,"image":null,"script":null,"disk_object":"disk.qcow2.zst.age","size_bytes":10,"sha256":"#{"0" * 64}","source_disk_virtual_size":100,"source_disk_bytes":50,"compression":"zstd","encryption":"age","age_recipient":"age1","extra":{}})
    Hotdish.db.writer.exec("INSERT INTO backups (host_id, vm_id, vm_name, kind, object_prefix, status, started_at, size_bytes, sha256, manifest) VALUES (1, ?, 'web01', 'manual', 'hotdish/web01/20261101T000000Z-1/', 'succeeded', ?, 10, ?, ?)", vm_id, NOW.to_unix - 40 * 86400, "0" * 64, manifest)
    Hotdish::Settings.set("backup.window_start_hour", "1")
    Hotdish::Settings.set("backup.window_end_hour", "6")
    Hotdish::Backups::Scheduler.run_drills(NOW)
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM drills", as: Int64).should eq(0)
    SpecSupport.free_slots(held)
  end

  it "marks a cancelled waiting backup cancelled without touching the host" do
    host = setup
    held = SpecSupport.hold_slots(1_i64)
    vm = Hotdish::VMs::Repo.find?(BackupSpecSupport.add_vm("web01")).not_nil!
    job_id = Hotdish::Backups::Service.backup_now(vm, actor)
    sleep 30.milliseconds
    Hotdish::Backups::Service.cancel(job_id, actor).should be_true
    BackupSpecSupport.wait_idle
    Hotdish::Jobs.find(job_id).not_nil!.status.should eq("cancelled")
    Hotdish.db.reader.query_one("SELECT status FROM backups WHERE vm_id = ?", vm.id, as: String).should eq("cancelled")
    host.backups.should be_empty
    SpecSupport.free_slots(held)
  end

  it "keeps a waiting backup through a panel restart and runs it afterwards" do
    host = setup
    Hotdish::Backups::Resumers.install_waiting
    vm_id = BackupSpecSupport.add_vm("web01")
    backup_id, _ = Hotdish::Backups::Store.begin_backup(1_i64, vm_id, "web01", "scheduled", "hotdish", Time.utc).not_nil!
    job_id = Hotdish.db.writer.exec("INSERT INTO jobs (host_id, vm_id, vm_name, kind, status, params, actor) VALUES (1, ?, 'web01', 'backup', 'waiting', ?, 'system')", vm_id, {"backup_id" => backup_id.to_s, "kind" => "scheduled"}.to_json).last_insert_id
    Hotdish.db.writer.exec("INSERT INTO job_slots (job_id, host_id) VALUES (?, 1)", job_id)
    Hotdish::Backups::Store.attach_job(backup_id, job_id)
    Hotdish::Backups::Recovery.settle_backups({} of Int64 => Hotdish::S3::Client)
    Hotdish.db.reader.query_one("SELECT status FROM backups WHERE id = ?", backup_id, as: String).should eq("running")
    Hotdish::Jobs::Slots.resume_on_boot.should eq(1)
    BackupSpecSupport.wait_idle
    Hotdish::Jobs.find(job_id).not_nil!.status.should eq("succeeded")
    host.backups.map(&.vm_name).should eq(["web01"])
    Hotdish.db.reader.query_one("SELECT status FROM backups WHERE id = ?", backup_id, as: String).should eq("succeeded")
  ensure
    {"backup", "drill", "restore"}.each { |kind| Hotdish::Jobs::Slots.unregister(kind) }
  end

  it "leaves a waiting drill alone when settling drills after a restart" do
    setup
    vm_id = BackupSpecSupport.add_vm("web01")
    job_id = Hotdish.db.writer.exec("INSERT INTO jobs (host_id, vm_id, kind, status, actor) VALUES (1, ?, 'drill', 'waiting', 'system')", vm_id).last_insert_id
    waiting = Hotdish::Backups::Store.insert_drill(vm_id, nil)
    Hotdish::Backups::Store.attach_drill_job(waiting, job_id)
    stale = Hotdish::Backups::Store.insert_drill(vm_id, nil)
    Hotdish::Backups::Store.interrupted_drills
    Hotdish::Backups::Store.drill(waiting).not_nil!.status.should eq("running")
    Hotdish::Backups::Store.drill(stale).not_nil!.status.should eq("failed")
  end
end
