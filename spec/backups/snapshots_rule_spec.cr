require "../spec_helper"
require "../../src/hotdish/fake_host/fake_host"

private def request(mode : Hotdish::HostTypes::RestoreMode, target : String) : Hotdish::HostTypes::RestoreRequest
  s3 = Hotdish::HostTypes::S3Target.new("https://s3.example.com", "us-east-1", "bucket", "hotdish", "ak", "sk", false)
  Hotdish::HostTypes::RestoreRequest.new(mode, "web01", target, "hotdish/web01/1/", s3, "AGE-SECRET-KEY-1", nil, 2, 2048_i64, "ubuntu22.04", "kvm", "0" * 64, 1_i64, 1_i64, 1_i64)
end

describe "backups and snapshots" do
  it "drops every snapshot before an in place restore swaps the disk" do
    host = Hotdish::FakeHost.new(1_i64, "fake", 0.0, 3)
    host.add_snapshot("web01", "hd-20261201T120000Z")
    host.add_snapshot("web01", "hd-20261201T130000Z")
    host.restore(request(Hotdish::HostTypes::RestoreMode::InPlace, "web01"), Hotdish::Jobs::MemoryReporter.new)
    host.snapshots("web01").should be_empty
    host.snapshot_calls.should eq(["delete web01 hd-20261201T130000Z", "delete web01 hd-20261201T120000Z"])
  end

  it "keeps the source VM's snapshots when restoring as a new VM" do
    host = Hotdish::FakeHost.new(1_i64, "fake", 0.0, 3)
    host.add_snapshot("web01", "hd-20261201T120000Z")
    host.restore(request(Hotdish::HostTypes::RestoreMode::AsNew, "web02"), Hotdish::Jobs::MemoryReporter.new)
    host.snapshots("web01").size.should eq(1)
    host.snapshots("web02").should be_empty
  end
end
