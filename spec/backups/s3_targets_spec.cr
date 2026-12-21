require "../spec_helper"
require "../../src/hotdish/backups/service"
require "../../src/hotdish/backups/scheduler"
require "./support/fake_s3"
require "./support/stubs"
require "./support/tools"

private def actor : Hotdish::Audit::Actor
  Hotdish::Audit::Actor.new("josh", "127.0.0.1")
end

private def finished_backup(host_id : Int64, vm_id : Int64, name : String, prefix : String, stamp : Int64 = 1_700_000_000_i64) : Int64
  manifest = %({"version":1,"hotdish_version":"x","vm_name":"#{name}","created_at":"2026-01-01T00:00:00Z","ip":null,"image":null,"script":null,"disk_object":"disk.qcow2.zst.age","size_bytes":10,"sha256":"#{"0" * 64}","source_disk_virtual_size":100,"source_disk_bytes":50,"compression":"zstd","encryption":"age","age_recipient":"age1","extra":{"osinfo":"debian12"}})
  id = Hotdish::Backups::Store.insert_backup(host_id, vm_id, name, "scheduled", prefix)
  Hotdish.db.writer.exec("UPDATE backups SET status = 'succeeded', manifest = ?, sha256 = ?, size_bytes = 10, started_at = ?, finished_at = ? WHERE id = ?", manifest, "0" * 64, stamp, stamp, id)
  id
end

describe Hotdish::Backups::S3Targets do
  it "uses the global target for a host without its own credentials" do
    BackupSpecSupport.reset
    BackupSpecSupport.configure_s3
    rack = BackupSpecSupport.add_host
    target = Hotdish::Backups::S3Targets.for_host(rack)
    target.access_key.should eq("AK")
    target.secret_key.should eq("SK")
    target.prefix.should eq("hotdish")
    target.bucket.should eq("bkt")
    Hotdish::Backups::S3Targets.custom?(rack).should be_false
  end

  it "uses the host's own keys and prefix when they are set" do
    BackupSpecSupport.reset
    BackupSpecSupport.configure_s3
    rack = BackupSpecSupport.add_host
    BackupSpecSupport.custom_s3(rack, "RACKKEY", "racksecret", "/rack-prefix/")
    target = Hotdish::Backups::S3Targets.for_host(rack)
    target.access_key.should eq("RACKKEY")
    target.secret_key.should eq("racksecret")
    target.prefix.should eq("rack-prefix")
    target.bucket.should eq("bkt")
    target.endpoint.should eq("http://127.0.0.1:9")
    Hotdish::Backups::S3Targets.for_host(1_i64).access_key.should eq("AK")
  end

  it "falls back to the global prefix when the host only has keys" do
    BackupSpecSupport.reset
    BackupSpecSupport.configure_s3
    rack = BackupSpecSupport.add_host
    BackupSpecSupport.custom_s3(rack, prefix: "  ")
    Hotdish::Backups::S3Targets.for_host(rack).prefix.should eq("hotdish")
  end

  it "raises Unavailable when s3 isn't set up or the stored keys can't be read" do
    BackupSpecSupport.reset
    rack = BackupSpecSupport.add_host
    Hotdish::Backups::S3Targets.for_host?(rack).should be_nil
    expect_raises(Hotdish::Backups::Unavailable, /S3 isn't set up yet/) { Hotdish::Backups::S3Targets.for_host(rack) }
    BackupSpecSupport.configure_s3
    Hotdish.db.writer.exec("UPDATE hosts SET s3_access_key = 'junk', s3_secret_key = 'junk' WHERE id = ?", rack)
    expect_raises(Hotdish::Backups::Unavailable, /can't decrypt the S3 keys stored for host/) { Hotdish::Backups::S3Targets.for_host(rack) }
  end

  it "lists a target for every host" do
    BackupSpecSupport.reset
    BackupSpecSupport.configure_s3
    rack = BackupSpecSupport.add_host
    BackupSpecSupport.custom_s3(rack)
    all = Hotdish::Backups::S3Targets.all_hosts
    all[rack].access_key.should eq("RACKKEY")
    all[1_i64].access_key.should eq("AK")
  end
end

describe "panel s3 operations on a host with its own keys" do
  it "backs up with the host's target" do
    BackupSpecSupport.reset
    BackupSpecSupport.configure_s3
    rack = BackupSpecSupport.add_host
    BackupSpecSupport.custom_s3(rack)
    host = BackupSpecSupport::StubHost.new(rack, "rack")
    Hotdish::Hosts.register(host)
    vm = Hotdish::VMs::Repo.find?(BackupSpecSupport.add_vm("web01", rack)).not_nil!
    Hotdish::Backups::Service.backup_now(vm, actor)
    BackupSpecSupport.wait_idle
    request = host.backups.first
    request.s3.as(Hotdish::HostTypes::S3Target).access_key.should eq("RACKKEY")
    request.object_prefix.should start_with("rack-prefix/web01/")
  end

  it "restores and drills with the target of the host that holds the backup" do
    BackupSpecSupport.reset
    BackupSpecSupport.configure_s3
    rack = BackupSpecSupport.add_host
    BackupSpecSupport.custom_s3(rack)
    host = BackupSpecSupport::StubHost.new(rack, "rack")
    Hotdish::Hosts.register(host)
    vm_id = BackupSpecSupport.add_vm("web01", rack)
    backup_id = finished_backup(rack, vm_id, "web01", "rack-prefix/web01/20260101T000000Z-1/")
    Hotdish::Backups::Service.restore(backup_id, "in_place", "web01", nil, actor)
    BackupSpecSupport.wait_idle
    host.restores.first.s3.not_nil!.access_key.should eq("RACKKEY")
    host.restores.first.s3.not_nil!.prefix.should eq("rack-prefix")
    Hotdish::Backups::Service.run_drill(Hotdish::VMs::Repo.find?(vm_id).not_nil!)
    BackupSpecSupport.wait_idle
    host.restores.last.mode.should eq(Hotdish::HostTypes::RestoreMode::Drill)
    host.restores.last.s3.not_nil!.access_key.should eq("RACKKEY")
  end

  it "restores a backup with no source vm using the osinfo in its manifest" do
    BackupSpecSupport.reset
    BackupSpecSupport.configure_s3
    host = BackupSpecSupport::StubHost.new(1_i64, "local")
    Hotdish::Hosts.register(host)
    vm_id = BackupSpecSupport.add_vm("web01")
    backup_id = finished_backup(1_i64, vm_id, "web01", "hotdish/web01/20260101T000000Z-1/")
    Hotdish.db.writer.exec("DELETE FROM vms WHERE id = ?", vm_id)
    Hotdish::Backups::Service.restore(backup_id, "new", nil, "web09", actor)
    BackupSpecSupport.wait_idle
    host.restores.first.osinfo.should eq("debian12")
  end

  it "prunes with the credentials of the host that owns each backup" do
    fake = FakeS3.new
    BackupSpecSupport.reset
    BackupSpecSupport.configure_s3(fake.endpoint)
    rack = BackupSpecSupport.add_host
    BackupSpecSupport.custom_s3(rack, "RACKKEY", "racksecret", "rack-prefix")
    vm_id = BackupSpecSupport.add_vm("web01", rack)
    Hotdish::Backups::Store.save_schedule(Hotdish::Backups::Schedule.new(vm_id, "daily", 3, 0, 1, 0, 30))
    old = "rack-prefix/web01/20260101T000000Z-1/"
    newer = "rack-prefix/web01/20260102T000000Z-2/"
    finished_backup(rack, vm_id, "web01", old, Time.utc(2026, 1, 1).to_unix)
    finished_backup(rack, vm_id, "web01", newer, Time.utc(2026, 1, 2).to_unix)
    [old, newer].each { |prefix| fake.objects["#{prefix}disk.qcow2.zst.age"] = Bytes[1] }
    fake.objects["#{old}manifest.json"] = Bytes[1]
    Hotdish::Backups::Pruner.run(vm_id, "web01", Hotdish::Jobs::MemoryReporter.new)
    fake.objects.keys.none?(&.starts_with?(old)).should be_true
    fake.objects.keys.any?(&.starts_with?(newer)).should be_true
    fake.credentials.uniq.should eq(["RACKKEY"])
    fake.close
  end

  it "settles interrupted backups and aborts uploads with each host's own target" do
    fake = FakeS3.new
    BackupSpecSupport.reset
    BackupSpecSupport.use_paths
    BackupSpecSupport.configure_s3(fake.endpoint)
    rack = BackupSpecSupport.add_host
    BackupSpecSupport.custom_s3(rack, "RACKKEY", "racksecret", "rack-prefix")
    vm_id = BackupSpecSupport.add_vm("web01", rack)
    id = Hotdish::Backups::Store.insert_backup(rack, vm_id, "web01", "scheduled", "rack-prefix/web01/20261201T030405Z-5/")
    prefix = "rack-prefix/web01/20261201T030405Z-5/"
    manifest = %({"version":1,"hotdish_version":"x","vm_name":"web01","created_at":"2026-12-01T03:04:05Z","ip":null,"image":null,"script":null,"disk_object":"disk.qcow2.zst.age","size_bytes":1234,"sha256":"#{"ab" * 32}","source_disk_virtual_size":100,"source_disk_bytes":50,"compression":"zstd","encryption":"age","age_recipient":"age1","extra":{}})
    fake.objects["#{prefix}disk.qcow2.zst.age"] = Bytes.new(1234)
    fake.objects["#{prefix}manifest.json"] = manifest.to_slice
    Hotdish::Backups.recover_on_boot
    Hotdish::Backups::Store.backup(id).not_nil!.status.should eq("succeeded")
    fake.credentials.includes?("RACKKEY").should be_true
    fake.close
  end

  it "only schedules vms whose host has a target" do
    BackupSpecSupport.reset
    host = BackupSpecSupport::StubHost.new(1_i64, "local")
    Hotdish::Hosts.register(host)
    BackupSpecSupport.add_vm("web01")
    Hotdish::Backups::Scheduler.run_schedules(Time.local)
    host.backups.should be_empty
  end
end
