require "../spec_helper"
require "../../src/hotdish/backups/scheduler"
require "./support/fake_s3"
require "./support/stubs"
require "./support/tools"

private def setup : BackupSpecSupport::StubHost
  BackupSpecSupport.reset
  host = BackupSpecSupport::StubHost.new(1_i64, "local")
  Hotdish::Hosts.register(host)
  BackupSpecSupport.configure_s3
  host
end

private NOW = Time.local(2026, 12, 1, 10, 0, 0)

private def add_backed_up_vm : Int64
  vm_id = BackupSpecSupport.add_vm("web01")
  Hotdish.db.writer.exec("INSERT INTO backups (host_id, vm_id, vm_name, kind, object_prefix, status, started_at) VALUES (1, ?, 'web01', 'manual', 'hotdish/web01/20261101T000000Z/', 'succeeded', ?)", vm_id, NOW.to_unix - 40 * 86400)
  vm_id
end

describe Hotdish::Backups::Scheduler do
  it "backs up due vms once per slot and only ready ones" do
    host = setup
    BackupSpecSupport.add_vm("web01")
    BackupSpecSupport.add_vm("web02", status: "provisioning")
    off = BackupSpecSupport.add_vm("web03")
    Hotdish::Backups::Service.update_schedule(off, "off", 3, 0, 7, 4, 30, Hotdish::Audit::Actor.system)
    Hotdish::Backups::Scheduler.run_schedules(NOW)
    BackupSpecSupport.wait_idle
    host.backups.map(&.vm_name).should eq(["web01"])
    Hotdish::Backups::Scheduler.run_schedules(NOW + 1.minute)
    BackupSpecSupport.wait_idle
    host.backups.size.should eq(1)
    Hotdish.db.reader.query_one("SELECT kind FROM backups WHERE vm_name = 'web01'", as: String).should eq("scheduled")
  end

  it "does nothing without s3 or with the host offline" do
    host = setup
    BackupSpecSupport.add_vm("web01")
    host.online = false
    Hotdish::Backups::Scheduler.run_schedules(NOW)
    host.backups.should be_empty
    host.online = true
    Hotdish::Settings.set("s3.bucket", "")
    Hotdish::Backups::Scheduler.run_schedules(NOW)
    host.backups.should be_empty
  end

  it "raises backup_overdue and resolves it after a good backup" do
    setup
    vm_id = BackupSpecSupport.add_vm("web01", created_at: 1_000_i64)
    Hotdish::Backups::Scheduler.check_overdue(NOW)
    Hotdish::Monitoring::Alerts.fired("backup_overdue").size.should eq(1)
    id = Hotdish::Backups::Store.insert_backup(1_i64, vm_id, "web01", "scheduled", "hotdish/web01/20261201T030000Z/")
    Hotdish.db.writer.exec("UPDATE backups SET status = 'succeeded', started_at = ?, finished_at = ? WHERE id = ?", NOW.to_unix - 3600, NOW.to_unix - 3000, id)
    Hotdish::Monitoring::Alerts.reset
    Hotdish::Backups::Scheduler.check_overdue(NOW)
    Hotdish::Monitoring::Alerts.fired("backup_overdue").should be_empty
    Hotdish::Monitoring::Alerts.calls.any? { |call| call.kind == "resolve" && call.rule == "backup_overdue" }.should be_true
  end

  describe "drills" do
    it "runs a drill outside the backup window" do
      host = setup
      add_backed_up_vm
      Hotdish::Backups::Scheduler.run_drills(Time.local(2026, 12, 1, 3, 0, 0))
      host.restores.should be_empty
      Hotdish::Backups::Scheduler.run_drills(NOW)
      BackupSpecSupport.wait_idle
      host.restores.size.should eq(1)
      host.restores.first.mode.should eq(Hotdish::HostTypes::RestoreMode::Drill)
      Hotdish::Backups::Scheduler.run_drills(NOW + 1.minute)
      BackupSpecSupport.wait_idle
      host.restores.size.should eq(1)
    end

    it "runs one drill at a time" do
      host = setup
      host.restore_error = nil
      add_backed_up_vm
      second = BackupSpecSupport.add_vm("web02")
      Hotdish.db.writer.exec("INSERT INTO backups (host_id, vm_id, vm_name, kind, object_prefix, status) VALUES (1, ?, 'web02', 'manual', 'hotdish/web02/20261101T000000Z/', 'succeeded')", second)
      Hotdish::Backups::Scheduler.run_drills(NOW)
      BackupSpecSupport.wait_idle
      host.restores.size.should eq(1)
    end

    it "skips vms with drills off and vms with no backups" do
      host = setup
      vm_id = add_backed_up_vm
      Hotdish::Backups::Service.update_schedule(vm_id, "daily", 3, 0, 7, 4, 0, Hotdish::Audit::Actor.system)
      BackupSpecSupport.add_vm("web02")
      Hotdish::Backups::Scheduler.run_drills(NOW)
      host.restores.should be_empty
    end

    it "raises drill_overdue when no drill has passed" do
      setup
      add_backed_up_vm
      Hotdish::Backups::Scheduler.check_overdue(NOW)
      Hotdish::Monitoring::Alerts.fired("drill_overdue").size.should eq(1)
    end
  end

  describe "database backup" do
    it "takes a local snapshot and prunes to the keep count when s3 is not configured" do
      BackupSpecSupport.reset
      BackupSpecSupport.use_paths
      Hotdish::Settings.set("db_backup.keep", "2")
      3.times { |index| File.write(File.join(Hotdish::Paths.database_backups, "hotdish-2026010#{index + 1}T020000Z.db"), "x") }
      job_id = Hotdish::Backups::DbBackup.enqueue
      BackupSpecSupport.wait_idle
      Hotdish::Jobs.find(job_id).not_nil!.status.should eq("succeeded")
      files = Dir.children(Hotdish::Paths.database_backups).sort
      files.size.should eq(2)
      files.last.should match(/\Ahotdish-\d{8}T\d{6}Z\.db\z/)
      DB.open("sqlite3://#{File.join(Hotdish::Paths.database_backups, files.last)}") do |db|
        db.query_one("SELECT COUNT(*) FROM settings", as: Int64).should be >= 1
      end
    end

    it "is due after the hour until a run exists" do
      BackupSpecSupport.reset
      BackupSpecSupport.use_paths
      Hotdish::Settings.set("db_backup.hour", "2")
      Hotdish::Backups::DbBackup.due?(Time.local(2026, 12, 1, 1, 0, 0)).should be_false
      Hotdish::Backups::DbBackup.due?(Time.local(2026, 12, 1, 2, 5, 0)).should be_true
      Hotdish::Backups::DbBackup.enqueue
      BackupSpecSupport.wait_idle
      Hotdish::Backups::DbBackup.due?(Time.local).should be_false
    end

    it "encrypts and uploads when s3 is configured, then prunes the bucket" do
      pending!("zstd is needed") unless BackupSpecSupport.which("zstd")
      fake = FakeS3.new
      BackupSpecSupport.reset
      BackupSpecSupport.use_paths
      BackupSpecSupport.use_fake_age
      BackupSpecSupport.configure_s3(fake.endpoint)
      Hotdish::Settings.set("db_backup.keep", "2")
      fake.objects["hotdish/_hotdish/db/20260101T020000Z.db.zst.age"] = Bytes[1]
      fake.objects["hotdish/_hotdish/db/20260102T020000Z.db.zst.age"] = Bytes[1]
      job_id = Hotdish::Backups::DbBackup.enqueue
      BackupSpecSupport.wait_idle
      Hotdish::Jobs.find(job_id).not_nil!.status.should eq("succeeded")
      keys = fake.objects.keys.sort
      keys.size.should eq(2)
      keys.first.should eq("hotdish/_hotdish/db/20260102T020000Z.db.zst.age")
      keys.last.should match(/\Ahotdish\/_hotdish\/db\/\d{8}T\d{6}Z\.db\.zst\.age\z/)
      row = Hotdish::Backups::Store.database_backups.first
      row.status.should eq("succeeded")
      row.kind.should eq("database")
      BackupSpecSupport.restore_tools
      fake.close
    end
  end

  it "marks rows left running by a restart as failed" do
    setup
    vm_id = BackupSpecSupport.add_vm("web01")
    id = Hotdish::Backups::Store.insert_backup(1_i64, vm_id, "web01", "manual", "x/")
    Hotdish::Backups::Store.interrupted
    Hotdish::Backups::Store.backup(id).not_nil!.status.should eq("failed")
  end
end
