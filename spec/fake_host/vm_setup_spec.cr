require "../spec_helper"
require "../../src/hotdish/fake_host/fake_host"
require "../local_host/support/builders"

private def fake_vm : Hotdish::FakeHost
  fake = Hotdish::FakeHost.new(1_i64, "fake", 0.0, 7)
  fake.provision(SpecSupport::Builders.spec(name: "setup01"), Hotdish::Jobs::MemoryReporter.new)
  fake
end

describe "FakeHost VM setup" do
  it "gives new VMs everything" do
    fake_vm.vm_features("setup01").complete?.should be_true
  end

  it "turns an older VM's setup on and waits for a full stop and start" do
    fake = fake_vm
    fake.make_older_setup("setup01")
    fake.vm_features("setup01").discard.should be_false
    fake.enable_vm_features("setup01").pending_restart.should be_true
    fake.power("setup01", Hotdish::HostTypes::PowerAction::Reboot)
    fake.vm_features("setup01").pending_restart.should be_true
    fake.power("setup01", Hotdish::HostTypes::PowerAction::Shutdown)
    fake.power("setup01", Hotdish::HostTypes::PowerAction::Start)
    fake.vm_features("setup01").pending_restart.should be_false
  end
end
