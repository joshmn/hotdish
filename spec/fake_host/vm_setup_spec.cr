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

  it "can pretend a VM crashed so the alert shows up in dev" do
    fake = Hotdish::FakeHost.new(1_i64, "fake", 0.0, 7)
    fake.provision(SpecSupport::Builders.spec(name: "boom01"), Hotdish::Jobs::MemoryReporter.new)
    fake.domain_stats.find! { |entry| entry.name == "boom01" }.crash_at.should be_nil
    fake.crash("boom01", "watchdog")
    stats = fake.domain_stats.find! { |entry| entry.name == "boom01" }
    stats.crash_kind.should eq("watchdog")
    stats.crash_at.should_not be_nil
    fake.vm_features("boom01").crash_recovery.should be_true
  end

  it "keeps the speed limits it was given at create and later" do
    fake = Hotdish::FakeHost.new(1_i64, "fake", 0.0, 7)
    limits = Hotdish::HostTypes::VmLimits.new(net_in_mbit: 30)
    fake.provision(SpecSupport::Builders.spec(name: "lim01").copy_with(limits: limits), Hotdish::Jobs::MemoryReporter.new)
    fake.vm_limits("lim01").should eq(limits)
    fake.sets_vm_limits?.should be_true
    fake.set_vm_limits("lim01", "52:54:00:aa:bb:10", Hotdish::HostTypes::VmLimits.new)
    fake.vm_limits("lim01").none?.should be_true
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
