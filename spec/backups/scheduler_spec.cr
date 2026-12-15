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

private def insert_good_backup(vm_id : Int64, name : String, number : Int32, started : Int64) : Nil
  manifest = %({"version":1,"hotdish_version":"x","vm_name":"#{name}","created_at":"2026-01-01T00:00:00Z","ip":null,"image":null,"script":null,"disk_object":"disk.qcow2.zst.age","size_bytes":10,"sha256":"#{"0" * 64}","source_disk_virtual_size":100,"source_disk_bytes":50,"compression":"zstd","encryption":"age","age_recipient":"age1","extra":{}})
  Hotdish.db.writer.exec("INSERT INTO backups (host_id, vm_id, vm_name, kind, object_prefix, status, started_at, size_bytes, sha256, manifest) VALUES (1, ?, ?, 'manual', ?, 'succeeded', ?, 10, ?, ?)", vm_id, name, "hotdish/#{name}/20261101T000000Z-#{number}/", started, "0" * 64, manifest)
end

private def drills_on(vm_id : Int64) : Nil
  Hotdish.db.writer.exec("INSERT INTO backup_schedules (vm_id, drill_interval_days) VALUES (?, 30) ON CONFLICT (vm_id) DO UPDATE SET drill_interval_days = 30", vm_id)
end

private def add_backed_up_vm : Int64
  vm_id = BackupSpecSupport.add_vm("web01")
  drills_on(vm_id)
  insert_good_backup(vm_id, "web01", 1, NOW.to_unix - 40 * 86400)
  vm_id
end

describe Hotdish::Backups::Scheduler do
  it "backs up due vms once per slot and only ready ones" do
    host = setup
    BackupSpecSupport.add_vm("web01")
    BackupSpecSupport.add_vm("web02", status: "provisioning")
    off = BackupSpecSupport.add_vm("web03")
    Hotdish::Backups::Schedules.update(off, "off", 3, 0, 7, 4, 30, Hotdish::Audit::Actor.system)
    Hotdish::Backups::Scheduler.run_schedules(NOW)
    BackupSpecSupport.wait_idle
    host.backups.map(&.vm_name).should eq(["web01"])
    Hotdish::Backups::Scheduler.run_schedules(NOW + 1.minute)
    BackupSpecSupport.wait_idle
    host.backups.size.should eq(1)
    Hotdish.db.reader.query_one("SELECT kind FROM backups WHERE vm_name = 'web01'", as: String).should eq("scheduled")
  end

  it "waits for the next slot when the vm was created after today's slot" do
    host = setup
    BackupSpecSupport.add_vm("web01", created_at: NOW.to_unix - 60)
    Hotdish::Backups::Scheduler.run_schedules(NOW)
    BackupSpecSupport.wait_idle
    host.backups.should be_empty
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
    BackupSpecSupport.fired("backup_overdue").size.should eq(1)
    id = Hotdish::Backups::Store.insert_backup(1_i64, vm_id, "web01", "scheduled", "hotdish/web01/20261201T030000Z/")
    Hotdish.db.writer.exec("UPDATE backups SET status = 'succeeded', started_at = ?, finished_at = ? WHERE id = ?", NOW.to_unix - 3600, NOW.to_unix - 3000, id)
    BackupSpecSupport.mark_alerts
    Hotdish::Backups::Scheduler.check_overdue(NOW)
    BackupSpecSupport.fired("backup_overdue").should be_empty
    BackupSpecSupport.resolved?("backup_overdue").should be_true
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
      drills_on(second)
      insert_good_backup(second, "web02", 2, NOW.to_unix - 40 * 86400)
      Hotdish::Backups::Scheduler.run_drills(NOW)
      BackupSpecSupport.wait_idle
      host.restores.size.should eq(1)
    end

    it "leaves a new vm's drills off" do
      host = setup
      vm_id = BackupSpecSupport.add_vm("web03")
      insert_good_backup(vm_id, "web03", 3, NOW.to_unix - 40 * 86400)
      Hotdish::Backups::Schedules.for_vm(vm_id).drills_enabled?.should be_false
      Hotdish::Backups::Scheduler.run_drills(NOW)
      Hotdish::Backups::Scheduler.check_overdue(NOW)
      host.restores.should be_empty
      BackupSpecSupport.fired("drill_overdue").should be_empty
    end

    it "skips vms with drills off and vms with no backups" do
      host = setup
      vm_id = add_backed_up_vm
      Hotdish::Backups::Schedules.update(vm_id, "daily", 3, 0, 7, 4, 0, Hotdish::Audit::Actor.system)
      BackupSpecSupport.add_vm("web02")
      Hotdish::Backups::Scheduler.run_drills(NOW)
      host.restores.should be_empty
    end

    it "resolves drill_overdue when drills are turned off" do
      setup
      vm_id = add_backed_up_vm
      Hotdish::Backups::Scheduler.check_overdue(NOW)
      BackupSpecSupport.fired("drill_overdue").size.should eq(1)
      BackupSpecSupport.mark_alerts
      Hotdish::Backups::Schedules.update(vm_id, "daily", 3, 0, 7, 4, 0, Hotdish::Audit::Actor.system)
      Hotdish::Backups::Scheduler.check_overdue(NOW)
      BackupSpecSupport.fired("drill_overdue").should be_empty
      BackupSpecSupport.resolved?("drill_overdue").should be_true
    end

    it "raises drill_overdue when no drill has passed" do
      setup
      add_backed_up_vm
      Hotdish::Backups::Scheduler.check_overdue(NOW)
      BackupSpecSupport.fired("drill_overdue").size.should eq(1)
    end
  end

  describe "database backup" do
    it "takes a local snapshot and prunes to the keep count when s3 is not configured" do
      BackupSpecSupport.reset
      BackupSpecSupport.use_paths
      Hotdish::Settings.set("db_backup.keep", "2")
      3.times { |index| File.write(File.join(Hotdish::Paths.database_backups, "hotdish-2026010#{index + 1}T020000Z.db"), "x") }
      job_id = Hotdish::Backups::DbBackup.enqueue.not_nil!
      BackupSpecSupport.wait_idle
      Hotdish::Jobs.find(job_id).not_nil!.status.should eq("succeeded")
      files = Dir.children(Hotdish::Paths.database_backups).sort
      files.size.should eq(2)
      files.last.should match(/\Ahotdish-\d{8}T\d{6}Z\.db\z/)
      DB.open("sqlite3://#{File.join(Hotdish::Paths.database_backups, files.last)}") do |db|
        db.query_one("SELECT COUNT(*) FROM settings", as: Int64).should be >= 1
      end
    end

    it "creates the snapshot file private from the start" do
      BackupSpecSupport.reset
      BackupSpecSupport.use_paths
      Hotdish::Backups::DbBackup.enqueue
      BackupSpecSupport.wait_idle
      path = Dir.glob(File.join(Hotdish::Paths.database_backups, "hotdish-*.db")).first
      File.info(path).permissions.value.should eq(0o600)
    end

    it "still takes a local snapshot when there are no hosts" do
      BackupSpecSupport.reset
      BackupSpecSupport.use_paths
      Hotdish.db.writer.exec("DELETE FROM subnets")
      Hotdish.db.writer.exec("DELETE FROM hosts")
      Hotdish::Backups::DbBackup.enqueue.should be_nil
      20.times do
        break unless Dir.glob(File.join(Hotdish::Paths.database_backups, "hotdish-*.db")).empty?
        sleep 100.milliseconds
      end
      Dir.glob(File.join(Hotdish::Paths.database_backups, "hotdish-*.db")).size.should eq(1)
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
      ["20260101T020000Z", "20260102T020000Z"].each do |stamp|
        Hotdish::Backups::Store.insert_backup(1_i64, nil, "_hotdish", "database", "hotdish/_hotdish/db/#{stamp}.db.zst.age")
        Hotdish.db.writer.exec("UPDATE backups SET status = 'succeeded' WHERE object_prefix = ?", "hotdish/_hotdish/db/#{stamp}.db.zst.age")
      end
      job_id = Hotdish::Backups::DbBackup.enqueue.not_nil!
      BackupSpecSupport.wait_idle
      Hotdish::Jobs.find(job_id).not_nil!.status.should eq("succeeded")
      keys = fake.objects.keys.sort
      keys.size.should eq(2)
      keys.first.should eq("hotdish/_hotdish/db/20260102T020000Z.db.zst.age")
      keys.last.should match(/\Ahotdish\/_hotdish\/db\/\d{8}T\d{6}Z\.db\.zst\.age\z/)
      rows = Hotdish::Backups::Store.database_backups
      rows.map(&.status).sort.should eq(["pruned", "succeeded", "succeeded"])
      rows.find(&.status.==("pruned")).not_nil!.object_prefix.should eq("hotdish/_hotdish/db/20260101T020000Z.db.zst.age")
      rows.all? { |row| row.kind == "database" }.should be_true
      BackupSpecSupport.restore_tools
      fake.close
    end
  end
end
