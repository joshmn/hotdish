require "./rigs"

describe "extra disks over the agent connection" do
  it "adds, grows and removes disks on the agent" do
    rig = LoopRig.new
    rig.start
    rig.settle
    disk = Hotdish::HostTypes::DataDisk.new("data", 20_i64)
    rig.remote.add_data_disk("web01", disk).should eq(Hotdish::HostTypes::DiskAttach.new("vdb", true))
    rig.remote.grow_data_disk("web01", disk.copy_with(size_gb: 30_i64, target: "vdb")).should be_false
    rig.remote.remove_data_disk("web01", disk)
    rig.remote.data_disks_ready?.should be_true
    calls = rig.agent.host.calls
    calls.should contain("add_data_disk web01 data 20")
    calls.should contain("grow_data_disk web01 data 30")
    calls.should contain("remove_data_disk web01 data")
  end

  it "passes the agent's reason through and tells you to update an old agent" do
    rig = LoopRig.new
    rig.start
    rig.settle
    host = rig.agent.host.as(SpecSupport::TestHost)
    host.disk_error = "web01 has no free disk slots left"
    expect_raises(Hotdish::Host::Error, "web01 has no free disk slots left") { rig.remote.add_data_disk("web01", Hotdish::HostTypes::DataDisk.new("data", 1_i64)) }
    host.disk_error = "unknown method add_data_disk"
    expect_raises(Hotdish::Host::Error, "update rack first, its agent is too old for extra disks") { rig.remote.add_data_disk("web01", Hotdish::HostTypes::DataDisk.new("data", 1_i64)) }
  end
end
