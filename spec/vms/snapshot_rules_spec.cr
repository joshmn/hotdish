require "./support/all"

class SnapshotStubHost < VMSpec::StubHost
  getter deleted_snapshots = [] of String
  property snapshot_names : Array(String) = [] of String
  property delete_error : String? = nil

  def list_snapshots(name : String) : Array(Hotdish::HostTypes::SnapshotInfo)
    calls << "list_snapshots #{name}"
    @snapshot_names.map { |snapshot| Hotdish::HostTypes::SnapshotInfo.new(snapshot, "", 1_796_126_400_i64, "running", 0_i64) }
  end

  def delete_snapshot(name : String, snapshot : String, reporter : Hotdish::Jobs::Reporter) : Nil
    message = @delete_error
    raise Hotdish::Host::Error.new(message) if message
    calls << "delete_snapshot #{name} #{snapshot}"
    @deleted_snapshots << snapshot
    @snapshot_names.delete(snapshot)
  end
end

private def make_vm(host : VMSpec::StubHost, name : String = "web01") : Hotdish::VMs::VM
  vm, _ = Hotdish::VMs::Service.create(VMSpec.params(name, protect: false), VMSpec.actor)
  VMSpec.wait_idle
  host.calls.clear
  Hotdish::VMs::Repo.find!(vm.id)
end

describe "vm-core snapshot rules" do
  it "deletes every snapshot, newest first, before removing the domain" do
    host = VMSpec.setup(SnapshotStubHost.new)
    VMSpec.seed_pool
    vm = make_vm(host)
    host.snapshot_names = ["hd-20261201T120000Z", "hd-20261201T130000Z"]
    job_id = Hotdish::VMs::Service.delete(vm, "web01", VMSpec.actor)
    VMSpec.wait_idle
    host.deleted_snapshots.should eq(["hd-20261201T130000Z", "hd-20261201T120000Z"])
    host.calls.index("delete_snapshot web01 hd-20261201T120000Z").not_nil!.should be < host.calls.index("remove_domain web01").not_nil!
    Hotdish::Jobs.find(job_id).not_nil!.status.should eq("succeeded")
    Hotdish::VMs::Repo.find?(vm.id).should be_nil
  end

  it "cleans up a failed VM the same way" do
    host = VMSpec.setup(SnapshotStubHost.new)
    VMSpec.seed_pool
    vm = make_vm(host)
    Hotdish::VMs::Repo.set_status(vm.id, "failed")
    host.snapshot_names = ["hd-20261201T120000Z"]
    Hotdish::VMs::Service.cleanup(Hotdish::VMs::Repo.find!(vm.id), "web01", VMSpec.actor)
    VMSpec.wait_idle
    host.deleted_snapshots.should eq(["hd-20261201T120000Z"])
    Hotdish::VMs::Repo.find?(vm.id).should be_nil
  end

  it "carries on and logs when the snapshots cannot be deleted" do
    host = VMSpec.setup(SnapshotStubHost.new)
    VMSpec.seed_pool
    vm = make_vm(host)
    host.snapshot_names = ["hd-20261201T120000Z"]
    host.delete_error = "the block job would not start"
    job_id = Hotdish::VMs::Service.delete(vm, "web01", VMSpec.actor)
    VMSpec.wait_idle
    Hotdish::Jobs.find(job_id).not_nil!.log.should contain("couldn't delete web01's snapshots, carrying on: the block job would not start")
    Hotdish::Jobs.find(job_id).not_nil!.status.should eq("succeeded")
    Hotdish::VMs::Repo.find?(vm.id).should be_nil
  end

  it "does not mind a host without snapshot support" do
    host = VMSpec.setup
    VMSpec.seed_pool
    vm = make_vm(host)
    job_id = Hotdish::VMs::Service.delete(vm, "web01", VMSpec.actor)
    VMSpec.wait_idle
    Hotdish::Jobs.find(job_id).not_nil!.status.should eq("succeeded")
  end

  it "refuses to grow the disk while snapshots exist and changes nothing" do
    host = VMSpec.setup(SnapshotStubHost.new)
    VMSpec.seed_pool
    vm = make_vm(host)
    host.snapshot_names = ["hd-20261201T120000Z"]
    error = expect_raises(Hotdish::VMs::Error, "delete web01's snapshots first, then grow the disk") do
      Hotdish::VMs::Service.resize(vm, 4, 4096_i64, 40_i64, false, VMSpec.actor)
    end
    error.should_not be_a(Hotdish::VMs::ValidationError)
    host.grown.should be_empty
    host.resources.should be_empty
    fresh = Hotdish::VMs::Repo.find!(vm.id)
    {fresh.vcpus, fresh.ram_mb, fresh.disk_gb}.should eq({2, 2048_i64, 20_i64})
  end

  it "still resizes cpu and ram while snapshots exist" do
    host = VMSpec.setup(SnapshotStubHost.new)
    VMSpec.seed_pool
    vm = make_vm(host)
    host.snapshot_names = ["hd-20261201T120000Z"]
    Hotdish::VMs::Service.resize(vm, 4, 4096_i64, nil, false, VMSpec.actor)
    host.resources.should eq([{"web01", 4, 4096_i64}])
  end

  it "grows the disk once the snapshots are gone" do
    host = VMSpec.setup(SnapshotStubHost.new)
    VMSpec.seed_pool
    vm = make_vm(host)
    Hotdish::VMs::Service.resize(vm, nil, nil, 40_i64, false, VMSpec.actor)
    host.grown.should eq([{"web01", 40_i64}])
  end
end
