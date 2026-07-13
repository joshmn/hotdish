require "../spec_helper"
require "../../src/hotdish/fake_host/fake_host"

describe "fake host backup chains" do
  it "builds incrementals on its own checkpoint and starts over after a snapshot or a bigger disk" do
    host = Hotdish::FakeHost.new(1_i64, "fake", 0.0, 7)
    target = Hotdish::HostTypes::S3Target.new("http://127.0.0.1:9", "us-east-1", "bkt", "hotdish", "AK", "SK", true)
    name = host.list_domains.first.name
    take = ->(n : Int32, parent : Hotdish::HostTypes::ChainParent?) do
      prefix = "hotdish/#{name}/20261201T03#{n.to_s.rjust(2, '0')}00Z-#{n}/"
      request = Hotdish::HostTypes::BackupRequest.new(name, prefix, target, "age1", {} of String => String, Hotdish::HostTypes::ChainPlan.new(true, parent))
      {Hotdish::Backups::Manifest.parse(host.backup(request, Hotdish::Jobs::MemoryReporter.new).manifest), prefix}
    end
    first, p1 = take.call(1, nil)
    first.full?.should be_true
    parent = Hotdish::HostTypes::ChainParent.new(p1, first.checkpoint.not_nil!, first.source_disk_virtual_size, 0_i64, [first.piece(p1)])
    second, _ = take.call(2, parent)
    second.incremental.should be_true
    (second.size_bytes < first.size_bytes).should be_true
    host.create_snapshot(name, "hd-20261201T040000Z", "")
    host.checkpoint(name).should be_nil
    host.delete_snapshot(name, "hd-20261201T040000Z", Hotdish::Jobs::MemoryReporter.new)
    third, p3 = take.call(3, parent)
    third.full?.should be_true
    parent = Hotdish::HostTypes::ChainParent.new(p3, third.checkpoint.not_nil!, third.source_disk_virtual_size, 0_i64, [third.piece(p3)])
    host.grow_disk(name, 200_i64)
    take.call(4, parent)[0].full?.should be_true
  end
end
