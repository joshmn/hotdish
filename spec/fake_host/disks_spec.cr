require "../spec_helper"
require "../../src/hotdish/fake_host/fake_host"

private def fake_s3 : Hotdish::HostTypes::S3Target
  Hotdish::HostTypes::S3Target.new("https://s3.example.com", "us-east-1", "bucket", "hotdish", "ak", "sk", false)
end

describe "FakeHost extra disks" do
  it "adds, grows and removes disks and counts them in capacity" do
    host = Hotdish::FakeHost.new(1_i64, "fake", 0.0, 7)
    before = host.capacity.disk_allocated_virtual_bytes
    attach = host.add_data_disk("web01", Hotdish::HostTypes::DataDisk.new("data", 10_i64))
    attach.should eq(Hotdish::HostTypes::DiskAttach.new("vdb", true))
    host.add_data_disk("build01", Hotdish::HostTypes::DataDisk.new("data", 5_i64)).live.should be_false
    host.capacity.disk_allocated_virtual_bytes.should eq(before + 15_i64 * 1024 * 1024 * 1024)
    expect_raises(Hotdish::Host::Error, /already has a disk called data/) { host.add_data_disk("web01", Hotdish::HostTypes::DataDisk.new("data", 1_i64)) }
    host.grow_data_disk("web01", Hotdish::HostTypes::DataDisk.new("data", 20_i64)).should be_true
    expect_raises(Hotdish::Host::Error, /can only grow/) { host.grow_data_disk("web01", Hotdish::HostTypes::DataDisk.new("data", 2_i64)) }
    host.remove_data_disk("web01", Hotdish::HostTypes::DataDisk.new("data", 20_i64))
    host.data_disks("web01").should be_empty
  end

  it "lists extra disks in the backup and brings them back on a restored vm" do
    host = Hotdish::FakeHost.new(1_i64, "fake", 0.0, 7)
    host.add_data_disk("web01", Hotdish::HostTypes::DataDisk.new("data", 10_i64))
    request = Hotdish::HostTypes::BackupRequest.new("web01", "hotdish/web01/20261201T120000Z-1/", fake_s3, "age1x", {} of String => String)
    result = host.backup(request, Hotdish::Jobs::MemoryReporter.new)
    disks = JSON.parse(result.manifest)["disks"].as_a
    disks.map(&.["name"].as_s).should eq(["data"])
    disks.first["object"].as_s.should eq("disk-data.qcow2.zst.age")
    disk = Hotdish::HostTypes::RestoreDisk.new("data", "disk-data.qcow2.zst.age", disks.first["sha256"].as_s, 1_i64, 10_i64 * 1024 * 1024 * 1024, 1_i64)
    restore = Hotdish::HostTypes::RestoreRequest.new(Hotdish::HostTypes::RestoreMode::AsNew, "web01", "web09", request.object_prefix, fake_s3, "AGE", nil, 2, 2048_i64, "ubuntu24.04", "kvm", result.sha256, result.size_bytes, 1_i64, 1_i64, data_disks: [disk])
    host.restore(restore, Hotdish::Jobs::MemoryReporter.new)
    host.data_disks("web09")["data"].size_gb.should eq(10)
    host.remove_domain("web09")
    host.data_disks("web09").should be_empty
  end
end
