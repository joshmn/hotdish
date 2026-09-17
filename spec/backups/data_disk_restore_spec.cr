require "../spec_helper"
require "../../src/hotdish/backups/service"
require "../../src/hotdish/backups/scheduler"
require "./support/fake_s3"
require "./support/stubs"

private def disk_env : BackupSpecSupport::StubHost
  host = BackupSpecSupport::StubHost.new(1_i64, "local")
  BackupSpecSupport.reset
  Hotdish::Hosts.register(host)
  BackupSpecSupport.configure_s3
  host
end

private def disk_actor : Hotdish::Audit::Actor
  Hotdish::Audit::Actor.new("josh", "127.0.0.1")
end

private def backup_with_disks(vm_id : Int64) : Int64
  gib = 1024_i64 * 1024 * 1024
  disks = [
    %({"name":"data","target":"vdb","object":"disk-data.qcow2.zst.age","size_bytes":11,"sha256":"#{"1" * 64}","virtual_size":#{gib * 50},"source_bytes":40}),
    %({"name":"logs","target":"vdc","object":"disk-logs.qcow2.zst.age","size_bytes":12,"sha256":"#{"2" * 64}","virtual_size":#{gib * 10},"source_bytes":41}),
  ]
  manifest = %({"version":1,"hotdish_version":"x","vm_name":"web01","created_at":"2026-01-01T00:00:00Z","ip":"10.0.0.5","image":"ubuntu-24.04","script":null,"disk_object":"disk.qcow2.zst.age","size_bytes":10,"sha256":"#{"0" * 64}","source_disk_virtual_size":100,"source_disk_bytes":50,"compression":"zstd","encryption":"age","age_recipient":"age1","extra":{"vcpus":"2","ram_mb":"2048","disk_gb":"20"},"disks":[#{disks.join(",")}]})
  id = Hotdish::Backups::Store.insert_backup(1_i64, vm_id, "web01", "manual", "pending-#{Random::Secure.hex(4)}")
  Hotdish.db.writer.exec("UPDATE backups SET object_prefix = ?, status = 'succeeded', manifest = ?, sha256 = ?, size_bytes = 10 WHERE id = ?", "hotdish/web01/20260101T000000Z-#{id}/", manifest, "0" * 64, id)
  id
end

private def add_disk_row(vm_id : Int64, name : String, target : String, size_gb : Int64, formatted : Bool = false) : Nil
  Hotdish.db.writer.exec("INSERT INTO vm_disks (vm_id, name, target, size_gb, formatted) VALUES (?, ?, ?, ?, ?)", vm_id, name, target, size_gb, formatted ? 1 : 0)
end

describe "restoring backups with extra disks" do
  it "sends every disk with the panel's checksums and recreates them on a new vm" do
    host = disk_env
    vm_id = BackupSpecSupport.add_vm("web01", locked: false)
    add_disk_row(vm_id, "data", "vdb", 50_i64, formatted: true)
    add_disk_row(vm_id, "logs", "vdc", 10_i64)
    backup_id = backup_with_disks(vm_id)
    Hotdish::Backups::Service.restore(backup_id, "new", nil, "web02", disk_actor)
    BackupSpecSupport.wait_idle
    request = host.restores.first
    request.data_disks.map(&.name).should eq(["data", "logs"])
    request.data_disks.first.sha256.should eq("1" * 64)
    request.data_disks.first.object.should eq("disk-data.qcow2.zst.age")
    copy = Hotdish::VMs::Repo.find_by_name?("web02").not_nil!
    rows = Hotdish.db.reader.query_all("SELECT name, target, size_gb, formatted FROM vm_disks WHERE vm_id = ? ORDER BY name", copy.id) { |rs| {rs.read(String), rs.read(String), rs.read(Int64), rs.read(Int64)} }
    rows.should eq([{"data", "vdb", 50_i64, 1_i64}, {"logs", "vdc", 10_i64, 0_i64}])
  end

  it "refuses in place when the vm no longer has a disk the backup has" do
    host = disk_env
    vm_id = BackupSpecSupport.add_vm("web01", locked: false)
    add_disk_row(vm_id, "data", "vdb", 50_i64)
    backup_id = backup_with_disks(vm_id)
    expect_raises(Hotdish::Backups::Error, "this backup has a disk called logs that web01 no longer has, so it can't be restored in place, restore it as a new VM instead") do
      Hotdish::Backups::Service.restore(backup_id, "in_place", "web01", nil, disk_actor)
    end
    host.restores.should be_empty
  end

  it "restores in place with every disk and records the sizes from the backup" do
    host = disk_env
    vm_id = BackupSpecSupport.add_vm("web01", locked: false)
    add_disk_row(vm_id, "data", "vdb", 80_i64)
    add_disk_row(vm_id, "logs", "vdc", 10_i64)
    backup_id = backup_with_disks(vm_id)
    Hotdish::Backups::Service.restore(backup_id, "in_place", "web01", nil, disk_actor)
    BackupSpecSupport.wait_idle
    host.restores.first.data_disks.size.should eq(2)
    Hotdish.db.reader.query_one("SELECT size_gb FROM vm_disks WHERE vm_id = ? AND name = 'data'", vm_id, as: Int64).should eq(50)
  end

  it "tells you to update a host whose agent can't restore extra disks" do
    host = disk_env
    host.disks_ready = false
    vm_id = BackupSpecSupport.add_vm("web01", locked: false)
    backup_id = backup_with_disks(vm_id)
    expect_raises(Hotdish::Backups::Unavailable, "update local first, its agent is too old to restore a backup with extra disks") do
      Hotdish::Backups::Service.restore(backup_id, "new", nil, "web02", disk_actor)
    end
    Hotdish::VMs::Repo.find_by_name?("web02").should be_nil
  end

  it "counts extra disks when checking room for a restore" do
    disk_env
    vm_id = BackupSpecSupport.add_vm("web01", locked: false)
    backup_id = backup_with_disks(vm_id)
    Hotdish::Backups::Service.manifest_disks(Hotdish::Backups::Store.backup(backup_id).not_nil!).sum(&.virtual_size).should eq(60_i64 * 1024 * 1024 * 1024)
    Hotdish::Backups::Service.data_disk_gb(vm_id).should eq(0)
  end
end
