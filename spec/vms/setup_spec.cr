require "./support/all"

class SetupHost < VMSpec::StubHost
  property discard : Bool = false
  property running : Bool = true

  def vm_features(name : String) : Hotdish::HostTypes::VmFeatures
    calls << "vm_features #{name}"
    Hotdish::HostTypes::VmFeatures.new(discard: discard, running: running, pending_restart: running && discard)
  end

  def enable_vm_features(name : String) : Hotdish::HostTypes::VmFeatures
    calls << "enable_vm_features #{name}"
    @discard = true
    vm_features(name)
  end
end

private def setup_vm(host : VMSpec::StubHost) : Hotdish::VMs::VM
  VMSpec.seed_pool
  vm, _ = Hotdish::VMs::Service.create(VMSpec.params("web01"), VMSpec.actor)
  VMSpec.wait_idle
  host.calls.clear
  Hotdish::VMs::Repo.find!(vm.id)
end

describe "VM setup" do
  it "turns features on, audits it and never touches power" do
    host = SetupHost.new
    VMSpec.setup(host)
    vm = setup_vm(host)
    Hotdish::VMs::Service.features(vm).discard.should be_false
    features = Hotdish::VMs::Service.enable_features(vm, VMSpec.actor)
    features.discard.should be_true
    features.pending_restart.should be_true
    host.calls.should contain("enable_vm_features web01")
    host.calls.none?(&.starts_with?("power")).should be_true
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM audit_log WHERE action = 'vm.features' AND result = 'ok'", as: Int64).should eq(1)
  end

  it "says plainly when the agent is too old" do
    host = VMSpec.setup
    vm = setup_vm(host)
    expect_raises(Hotdish::VMs::Error, /update local first, its agent is too old/) do
      Hotdish::VMs::Service.enable_features(vm, VMSpec.actor)
    end
    expect_raises(Hotdish::VMs::Error, /update local first, its agent is too old/) do
      Hotdish::VMs::Service.features(vm)
    end
  end
end
