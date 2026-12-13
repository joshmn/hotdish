require "../spec_helper"
require "../../src/hotdish/backups/scheduler"
require "../../src/hotdish/backups/local_pipeline"
require "./support/fake_s3"
require "./support/stubs"
require "./support/tools"

private def setup : {BackupSpecSupport::StubHost, FakeS3}
  BackupSpecSupport.reset
  BackupSpecSupport.use_paths
  host = BackupSpecSupport::StubHost.new(1_i64, "local")
  Hotdish::Hosts.register(host)
  fake = FakeS3.new
  BackupSpecSupport.configure_s3(fake.endpoint)
  {host, fake}
end

private def running_row(vm_id : Int64, name : String, number : Int32) : {Int64, String}
  id = Hotdish::Backups::Store.insert_backup(1_i64, vm_id, name, "manual", "pending-#{number}")
  prefix = "hotdish/#{name}/20261201T030405Z-#{id}/"
  Hotdish.db.writer.exec("UPDATE backups SET object_prefix = ? WHERE id = ?", prefix, id)
  {id, prefix}
end

private def manifest_text(size : Int64) : String
  %({"version":1,"hotdish_version":"x","vm_name":"web01","created_at":"2026-12-01T03:04:05Z","ip":null,"image":null,"script":null,"disk_object":"disk.qcow2.zst.age","size_bytes":#{size},"sha256":"#{"ab" * 32}","source_disk_virtual_size":100,"source_disk_bytes":50,"compression":"zstd","encryption":"age","age_recipient":"age1","extra":{}})
end

describe "Hotdish::Backups.recover_on_boot" do
  it "marks a running backup succeeded when its manifest made it to the bucket" do
    _, fake = setup
    vm_id = BackupSpecSupport.add_vm("web01")
    id, prefix = running_row(vm_id, "web01", 1)
    fake.objects["#{prefix}disk.qcow2.zst.age"] = Bytes.new(1234)
    fake.objects["#{prefix}manifest.json"] = manifest_text(1234).to_slice
    Hotdish::Backups.recover_on_boot
    row = Hotdish::Backups::Store.backup(id).not_nil!
    row.status.should eq("succeeded")
    row.size_bytes.should eq(1234)
    row.sha256.should eq("ab" * 32)
    row.manifest.should_not be_nil
    fake.close
  end

  it "fails it and deletes the partial objects when there is no manifest" do
    _, fake = setup
    vm_id = BackupSpecSupport.add_vm("web01")
    id, prefix = running_row(vm_id, "web01", 1)
    fake.objects["#{prefix}disk.qcow2.zst.age"] = Bytes.new(10)
    Hotdish::Backups.recover_on_boot
    row = Hotdish::Backups::Store.backup(id).not_nil!
    row.status.should eq("failed")
    row.error.should eq("the panel restarted while this backup was running")
    fake.objects.should be_empty
    fake.close
  end

  it "does not trust a manifest whose disk object has the wrong size" do
    _, fake = setup
    vm_id = BackupSpecSupport.add_vm("web01")
    id, prefix = running_row(vm_id, "web01", 1)
    fake.objects["#{prefix}disk.qcow2.zst.age"] = Bytes.new(99)
    fake.objects["#{prefix}manifest.json"] = manifest_text(1234).to_slice
    Hotdish::Backups.recover_on_boot
    Hotdish::Backups::Store.backup(id).not_nil!.status.should eq("failed")
    fake.objects.should be_empty
    fake.close
  end

  it "fails interrupted database rows and drills" do
    _, fake = setup
    vm_id = BackupSpecSupport.add_vm("web01")
    db_id = Hotdish::Backups::Store.insert_backup(1_i64, nil, "_hotdish", "database", "hotdish/_hotdish/db/20261201T020000Z.db.zst.age")
    drill_id = Hotdish::Backups::Store.insert_drill(vm_id, nil)
    Hotdish::Backups.recover_on_boot
    Hotdish::Backups::Store.backup(db_id).not_nil!.status.should eq("failed")
    Hotdish::Backups::Store.drills(vm_id).find { |drill| drill.id == drill_id }.not_nil!.status.should eq("failed")
    fake.close
  end

  it "fails running rows without s3 at all" do
    BackupSpecSupport.reset
    BackupSpecSupport.use_paths
    Hotdish::Hosts.register(BackupSpecSupport::StubHost.new(1_i64, "local"))
    vm_id = BackupSpecSupport.add_vm("web01")
    id, _ = running_row(vm_id, "web01", 1)
    Hotdish::Backups.recover_on_boot
    Hotdish::Backups::Store.backup(id).not_nil!.status.should eq("failed")
  end

  it "aborts incomplete multipart uploads under the prefix" do
    _, fake = setup
    fake.uploads["orphan"] = {} of Int32 => Bytes
    fake.upload_keys["orphan"] = "hotdish/web01/20261201T030405Z-1/disk.qcow2.zst.age"
    fake.uploads["foreign"] = {} of Int32 => Bytes
    fake.upload_keys["foreign"] = "somebody/else"
    Hotdish::Backups.recover_on_boot
    fake.aborted.should eq(["orphan"])
    fake.close
  end

  it "asks every online host to drop stuck libvirt jobs for known vms" do
    host, fake = setup
    BackupSpecSupport.add_vm("web01")
    BackupSpecSupport.add_vm("web02")
    Hotdish::Backups.recover_on_boot
    host.cancelled_jobs.sort.should eq(["web01", "web02"])
    fake.close
  end

  it "deletes identity files and stale scratch but leaves other files" do
    _, fake = setup
    scratch = Hotdish::Paths.scratch
    Dir.mkdir_p(scratch)
    stale = ["identity-abc123", "web01-backup.xml", "web01-20261201T030405Z.qcow2", "web02-netplan.yaml", "web02-domain.xml", "hotdish-drill.xml"]
    stale.each { |name| File.write(File.join(scratch, name), "x") }
    File.write(File.join(scratch, "keep.txt"), "x")
    Dir.mkdir_p(Hotdish::Paths.disks)
    File.write(File.join(Hotdish::Paths.disks, "web03.qcow2.restoring"), "x")
    File.write(File.join(Hotdish::Paths.disks, "web03.qcow2"), "x")
    Hotdish::Backups.recover_on_boot
    Dir.children(scratch).should eq(["keep.txt"])
    Dir.children(Hotdish::Paths.disks).should eq(["web03.qcow2"])
    fake.close
  end

  it "keeps going when a step fails" do
    host, fake = setup
    fake.close
    vm_id = BackupSpecSupport.add_vm("web01")
    id, _ = running_row(vm_id, "web01", 1)
    Hotdish::Backups.recover_on_boot
    Hotdish::Backups::Store.backup(id).not_nil!.status.should eq("failed")
    host.cancelled_jobs.should eq(["web01"])
  end

  it "raises an alert for every backup the restart cost" do
    _, fake = setup
    vm_id = BackupSpecSupport.add_vm("web01")
    running_row(vm_id, "web01", 1)
    Hotdish::Backups::Store.insert_backup(1_i64, nil, "_hotdish", "database", "hotdish/_hotdish/db/20261201T020000Z.db.zst.age")
    Hotdish::Backups.recover_on_boot
    BackupSpecSupport.fired("backup_failed").map(&.subject).sort!.should eq(["controller:db", "vm:web01"])
    fake.close
  end

  it "raises the alert when a lost agent job's backup didn't finish" do
    _, fake = setup
    vm_id = BackupSpecSupport.add_vm("web01")
    id, _ = running_row(vm_id, "web01", 1)
    job_id = Hotdish.db.writer.exec("INSERT INTO jobs (host_id, vm_id, vm_name, kind, status, actor) VALUES (1, ?, 'web01', 'backup', 'failed', 'system')", vm_id).last_insert_id
    Hotdish::Backups::Store.attach_job(id, job_id)
    Hotdish::Backups::Recovery.settle_after_restart(job_id)
    BackupSpecSupport.fired("backup_failed").first.message.should contain("the panel restarted")
    fake.close
  end

  it "keeps the alert when the uploaded backup can't be restored" do
    _, fake = setup
    vm_id = BackupSpecSupport.add_vm("web01")
    id, prefix = running_row(vm_id, "web01", 1)
    Hotdish::Monitoring::Alerts.fire("backup_failed", "vm:web01", "the last one failed", 1_i64)
    fake.objects["#{prefix}disk.qcow2.zst.age"] = Bytes.new(1234)
    orphan = manifest_text(1234).sub(%("extra":{}), %("extra":{},"incremental":true,"parent":"hotdish/web01/20261101T030405Z-99/","parent_checkpoint":"gone"))
    fake.objects["#{prefix}manifest.json"] = orphan.to_slice
    Hotdish::Backups.recover_on_boot
    row = Hotdish::Backups::Store.backup(id).not_nil!
    row.status.should eq("failed")
    row.error.to_s.should contain("can't be restored")
    alerts = Hotdish::Monitoring::Alerts.firing_for("backup_failed")
    alerts.map(&.subject).should eq(["vm:web01"])
    alerts.first.message.should contain("can't be restored")
    fake.close
  end
end
