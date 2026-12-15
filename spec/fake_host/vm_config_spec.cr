require "../spec_helper"
require "../../src/hotdish/fake_host/fake_host"
require "../../src/hotdish/vms/pending"
require "../local_host/support/builders"

private def fake_config_vm(name : String = "conf01") : Hotdish::FakeHost
  fake = Hotdish::FakeHost.new(1_i64, "fake", 0.0, 7)
  fake.provision(SpecSupport::Builders.spec(name: name).copy_with(cpu_mode: "host-model", watchdog: false), Hotdish::Jobs::MemoryReporter.new)
  fake
end

describe "FakeHost VM config" do
  it "starts with the saved setup running" do
    config = fake_config_vm.vm_config("conf01")
    config.saved.cpu_mode.should eq("host-model")
    config.running.should eq(config.saved)
    Hotdish::VMs::Pending.diff(config).should be_empty
  end

  it "keeps a change waiting until a full stop and start" do
    fake = fake_config_vm
    fake.change_vm_config("conf01", Hotdish::HostTypes::VmConfigChange.new(cpu_mode: "host-passthrough", watchdog: true))
    fake.set_resources("conf01", 4, nil)
    Hotdish::VMs::Pending.diff(fake.vm_config("conf01")).map(&.key).should eq(["vcpus", "cpu_mode", "watchdog"])
    fake.power("conf01", Hotdish::HostTypes::PowerAction::Reboot)
    Hotdish::VMs::Pending.diff(fake.vm_config("conf01")).size.should eq(3)
    fake.power("conf01", Hotdish::HostTypes::PowerAction::Shutdown)
    fake.vm_config("conf01").running.should be_nil
    fake.power("conf01", Hotdish::HostTypes::PowerAction::Start)
    Hotdish::VMs::Pending.diff(fake.vm_config("conf01")).should be_empty
  end

  it "shows a disk that couldn't be added live as waiting" do
    fake = fake_config_vm
    fake.hot_add_works = false
    fake.add_data_disk("conf01", Hotdish::HostTypes::DataDisk.new("data", 10_i64))
    Hotdish::VMs::Pending.diff(fake.vm_config("conf01")).map(&.key).should eq(["disks"])
    fake.hot_add_works = true
    fake.add_data_disk("conf01", Hotdish::HostTypes::DataDisk.new("logs", 10_i64))
    Hotdish::VMs::Pending.diff(fake.vm_config("conf01")).first.before.should eq("vda, vdc")
  end

  it "changes autostart and refuses an unknown cpu mode" do
    fake = fake_config_vm
    fake.change_vm_config("conf01", Hotdish::HostTypes::VmConfigChange.new(autostart: false)).autostart.should be_false
    fake.domain("conf01").not_nil!.autostart.should be_false
    expect_raises(Hotdish::Host::Error) { fake.change_vm_config("conf01", Hotdish::HostTypes::VmConfigChange.new(cpu_mode: "max")) }
  end
end

describe "FakeHost CPU placement" do
  it "pins to a node, waits for a restart and refuses a node it doesn't have" do
    fake = fake_config_vm
    nodes = fake.vm_config("conf01").numa_nodes.not_nil!
    nodes.size.should eq(2)
    fake.change_vm_config("conf01", Hotdish::HostTypes::VmConfigChange.new(numa: Hotdish::HostTypes::NumaPin.new(1, false)))
    fake.vm_config("conf01").saved.numa_node(nodes).try(&.id).should eq(1)
    Hotdish::VMs::Pending.diff(fake.vm_config("conf01")).map(&.key).should eq(["placement"])
    fake.power("conf01", Hotdish::HostTypes::PowerAction::Shutdown)
    fake.power("conf01", Hotdish::HostTypes::PowerAction::Start)
    Hotdish::VMs::Pending.diff(fake.vm_config("conf01")).should be_empty
    expect_raises(Hotdish::Host::Error, /no NUMA node 5/) do
      fake.change_vm_config("conf01", Hotdish::HostTypes::VmConfigChange.new(numa: Hotdish::HostTypes::NumaPin.new(5, false)))
    end
  end

  it "makes a VM already pinned when the spec asks" do
    fake = Hotdish::FakeHost.new(1_i64, "fake", 0.0, 7)
    fake.provision(SpecSupport::Builders.spec(name: "pin01").copy_with(numa: Hotdish::HostTypes::NumaPin.new(0, true)), Hotdish::Jobs::MemoryReporter.new)
    config = fake.vm_config("pin01")
    config.saved.numa_node(config.numa_nodes.not_nil!).try(&.id).should eq(0)
    Hotdish::VMs::Pending.diff(config).should be_empty
  end
end
