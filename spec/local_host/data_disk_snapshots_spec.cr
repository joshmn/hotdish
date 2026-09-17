require "../spec_helper"
require "./support/snapshot_script"
require "./support/stubs"

describe "LocalHost snapshots with extra disks" do
  it "takes an external overlay of every disk and leaves the cdrom alone" do
    harness = SpecSupport::Harness.new
    harness.host.block_poll_interval = 0.seconds
    script = SpecSupport::SnapshotScript.new(harness.runner)
    script.lay_out
    script.install
    data = Hotdish::Paths.data_disk("web01", "data")
    File.write(data, "data")
    harness.runner.handle do |command, args, _|
      next unless command == "virsh" && args[2]? == "domblklist"
      SpecSupport::ScriptedRunner.result(" Type   Device   Target   Source\n------\n file   disk     vda      #{script.active}\n file   disk     vdb      #{data}\n file   cdrom    sda      -\n")
    end
    harness.host.create_snapshot("web01", "hd-20261201T140000Z", "")
    call = script.virsh_calls("snapshot-create-as").first
    specs = call.args.each_cons(2).select { |pair| pair[0] == "--diskspec" }.map(&.[1]).to_a
    specs.should eq([
      "vda,file=#{SpecSupport::SnapshotScript.base}.hd-20261201T140000Z,snapshot=external,driver=qcow2",
      "vdb,file=#{data}.hd-20261201T140000Z,snapshot=external,driver=qcow2",
      "sda,snapshot=no",
    ])
  end
end
