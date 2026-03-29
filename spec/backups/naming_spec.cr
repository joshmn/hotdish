require "../spec_helper"
require "../../src/hotdish/backups/naming"
require "../../src/hotdish/backups/manifest"

describe Hotdish::Backups::Naming do
  it "formats the object prefix with a utc timestamp" do
    time = Time.utc(2026, 12, 1, 3, 4, 5)
    Hotdish::Backups::Naming.timestamp(time).should eq("20261201T030405Z")
    Hotdish::Backups::Naming.object_prefix("hotdish", "web01", time, 42_i64).should eq("hotdish/web01/20261201T030405Z-42/")
  end

  it "converts local times to utc" do
    time = Time.local(2026, 12, 1, 22, 0, 0, location: Time::Location.fixed("x", -6 * 3600))
    Hotdish::Backups::Naming.timestamp(time).should eq("20261202T040000Z")
  end

  it "copes with a blank or slashed base prefix" do
    time = Time.utc(2026, 1, 2, 3, 4, 5)
    Hotdish::Backups::Naming.object_prefix("", "web01", time, 1_i64).should eq("web01/20260102T030405Z-1/")
    Hotdish::Backups::Naming.object_prefix("/a/b/", "web01", time, 9_i64).should eq("a/b/web01/20260102T030405Z-9/")
  end

  it "parses timestamps back" do
    Hotdish::Backups::Naming.parse_timestamp("20261201T030405Z").should eq(Time.utc(2026, 12, 1, 3, 4, 5))
    Hotdish::Backups::Naming.parse_timestamp("nope").should be_nil
  end

  it "only accepts prefixes shaped like a backup" do
    valid = ["hotdish/web01/20261201T030405Z-1/", "web01/20261201T030405Z-22/", "a/b/web01/20261201T030405Z-333/"]
    invalid = ["hotdish/", "", "hotdish/web01/", "hotdish/web01/20261201T030405Z-1", "20261201T030405Z-1/", "hotdish/web01/2026-12-01/", "hotdish/web01/20261201T030405Z/", "hotdish/web01/20261201T030405Z-/", "hotdish/../20261201T030405Z-1/", "hotdish/web01/20261201T030405Z-x/"]
    valid.each { |prefix| Hotdish::Backups::Naming.valid_prefix?(prefix).should be_true }
    invalid.each { |prefix| Hotdish::Backups::Naming.valid_prefix?(prefix).should be_false }
  end

  it "reads the timestamp back out of a prefix" do
    Hotdish::Backups::Naming.prefix_timestamp("hotdish/web01/20261201T030405Z-42/").should eq(Time.utc(2026, 12, 1, 3, 4, 5))
    Hotdish::Backups::Naming.prefix_timestamp("hotdish/web01/").should be_nil
  end

  it "builds database object keys" do
    time = Time.utc(2026, 12, 1, 2, 0, 0)
    Hotdish::Backups::Naming.db_key("hotdish", time).should eq("hotdish/_hotdish/db/20261201T020000Z.db.zst.age")
    Hotdish::Backups::Naming.db_prefix("").should eq("_hotdish/db/")
    Hotdish::Backups::Naming.db_local_name(time).should eq("hotdish-20261201T020000Z.db")
  end

  it "names drill vms by source and date" do
    Hotdish::Backups::Naming.drill_name("web01", Time.utc(2026, 12, 1, 8)).should eq("drill-web01-20261201")
  end

  it "keeps drill names within 63 characters for long vm names" do
    name = Hotdish::Backups::Naming.drill_name("a" * 47 + "-" + "b" * 15, Time.utc(2026, 12, 1, 8))
    name.size.should be <= 63
    name.should eq("drill-#{"a" * 47}-20261201")
  end
end

describe Hotdish::Backups::Manifest do
  it "carries size, checksum, version and the source facts" do
    request = Hotdish::HostTypes::BackupRequest.new(
      "web01", "hotdish/web01/20261201T030405Z/",
      Hotdish::HostTypes::S3Target.new("", "us-east-1", "b", "hotdish", "a", "s", false),
      "age1abc", {"ip" => "192.168.10.21", "image" => "ubuntu-24.04", "script" => "baseline", "vcpus" => "2", "ram_mb" => "2048"}
    )
    upload = Hotdish::S3::Upload.new(12345_i64, "ab" * 32, 3)
    manifest = Hotdish::Backups::Manifest.build(request, upload, 21474836480_i64, 987654_i64, Time.utc(2026, 12, 1, 3, 4, 5))
    json = JSON.parse(manifest.to_text)
    json["version"].as_i.should eq(1)
    json["hotdish_version"].as_s.should eq(Hotdish::VERSION)
    json["vm_name"].as_s.should eq("web01")
    json["created_at"].as_s.should eq("2026-12-01T03:04:05Z")
    json["ip"].as_s.should eq("192.168.10.21")
    json["image"].as_s.should eq("ubuntu-24.04")
    json["script"].as_s.should eq("baseline")
    json["disk_object"].as_s.should eq("disk.qcow2.zst.age")
    json["size_bytes"].as_i64.should eq(12345)
    json["sha256"].as_s.should eq("ab" * 32)
    json["source_disk_virtual_size"].as_i64.should eq(21474836480)
    json["source_disk_bytes"].as_i64.should eq(987654)
    json["age_recipient"].as_s.should eq("age1abc")
    json["extra"]["ram_mb"].as_s.should eq("2048")
    json["extra"].as_h.has_key?("ip").should be_false
  end

  it "round trips and rejects junk" do
    request = Hotdish::HostTypes::BackupRequest.new("w", "x/w/20261201T030405Z/", Hotdish::HostTypes::S3Target.new("", "r", "b", "p", "a", "s", false), "age1", {} of String => String)
    manifest = Hotdish::Backups::Manifest.build(request, Hotdish::S3::Upload.new(1_i64, "0" * 64, 1), 10_i64, 5_i64, Time.utc(2026, 1, 1))
    parsed = Hotdish::Backups::Manifest.parse(manifest.to_text)
    parsed.sha256.should eq("0" * 64)
    parsed.ip.should be_nil
    parsed.created_time.should eq(Time.utc(2026, 1, 1))
    expect_raises(Hotdish::Backups::Error, /manifest/) { Hotdish::Backups::Manifest.parse("{}") }
    expect_raises(Hotdish::Backups::Error, /manifest/) { Hotdish::Backups::Manifest.parse("nope") }
  end
end
