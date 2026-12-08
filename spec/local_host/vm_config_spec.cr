require "../spec_helper"
require "xml"
require "./support/harness"
require "../../src/hotdish/vms/pending"

private def kvm_xml : String
  SpecSupport.fixture("local_host/dumpxml_tuning_old.xml")
end

private def model_xml : String
  kvm_xml.sub("<cpu mode='host-passthrough' check='none' migratable='on'/>", "<cpu mode='host-model' check='partial'><topology sockets='1' dies='1' cores='2' threads='1'/><feature policy='require' name='vmx'/></cpu>")
end

private def config_harness(inactive : String, live : String?, state : String = "running", autostart : Bool = true) : SpecSupport::Harness
  harness = SpecSupport::Harness.new(state)
  harness.runner.handle do |command, args, _|
    next unless command == "virsh" && args[2]? == "dumpxml"
    SpecSupport::ScriptedRunner.result(args[3]? == "--inactive" ? inactive : (live || inactive))
  end
  info = SpecSupport.fixture("local_host/dominfo_running.txt").sub("hdl-t3", "web01")
  info = info.sub("Autostart:      enable", "Autostart:      disable") unless autostart
  harness.runner.on("virsh", "-c", "qemu:///system", "dominfo", "web01", stdout: info)
  harness
end

private def defined(harness : SpecSupport::Harness) : XML::Node
  call = harness.runner.find("virsh", "-c", "qemu:///system", "define", "/dev/stdin").not_nil!
  XML.parse(call.input.not_nil!)
end

describe Hotdish::LocalHost::VmConfigXml do
  it "reads vCPUs, memory, the CPU model, the watchdog, features and disks" do
    setup = Hotdish::LocalHost::VmConfigXml.read(kvm_xml)
    setup.vcpus.should eq(2)
    setup.ram_mb.should eq(2048)
    setup.cpu_mode.should eq("host-passthrough")
    setup.passthrough?.should be_true
    setup.watchdog.should be_false
    setup.disks.should eq(["vda"])
    Hotdish::LocalHost::VmConfigXml.kvm?(kvm_xml).should be_true
  end

  it "reads the CPU model name libvirt fills in for a running VM, and qemu's max CPU" do
    running = SpecSupport.fixture("local_host/dumpxml_running.xml")
    setup = Hotdish::LocalHost::VmConfigXml.read(running)
    setup.cpu_mode.should eq("custom")
    setup.cpu_model.should eq("max")
    Hotdish::VMs::Pending.cpu_label(setup).should eq("QEMU's max CPU")
    Hotdish::LocalHost::VmConfigXml.kvm?(running).should be_false
  end

  it "uses the current vCPU count when the maximum is higher" do
    xml = kvm_xml.sub("<vcpu placement='static'>2</vcpu>", "<vcpu placement='static' current='2'>8</vcpu>")
    Hotdish::LocalHost::VmConfigXml.read(xml).vcpus.should eq(2)
  end

  it "switches host-passthrough to host-model and back, keeping the topology and dropping the old features" do
    to_model = Hotdish::LocalHost::VmConfigXml.with_cpu_mode(kvm_xml, "host-model")
    cpu = XML.parse(to_model).xpath_node("/domain/cpu").not_nil!
    cpu["mode"].should eq("host-model")
    cpu["check"].should eq("partial")
    cpu["migratable"]?.should be_nil

    to_passthrough = Hotdish::LocalHost::VmConfigXml.with_cpu_mode(model_xml, "host-passthrough")
    cpu = XML.parse(to_passthrough).xpath_node("/domain/cpu").not_nil!
    cpu["mode"].should eq("host-passthrough")
    cpu["migratable"].should eq("on")
    cpu.xpath_node("topology").not_nil!["cores"].should eq("2")
    cpu.xpath_node("feature").should be_nil
    XML.parse(to_passthrough).xpath_nodes("/domain/cpu").size.should eq(1)
  end

  it "adds a cpu element when the definition has none" do
    xml = kvm_xml.sub("<cpu mode='host-passthrough' check='none' migratable='on'/>", "")
    changed = Hotdish::LocalHost::VmConfigXml.with_cpu_mode(xml, "host-passthrough")
    XML.parse(changed).xpath_node("/domain/cpu").not_nil!["mode"].should eq("host-passthrough")
  end

  it "refuses an unknown mode and a VM that doesn't run on KVM" do
    expect_raises(Hotdish::Host::Error, /host-model or host-passthrough/) { Hotdish::LocalHost::VmConfigXml.with_cpu_mode(kvm_xml, "maximum") }
    qemu = kvm_xml.sub("<domain type='kvm'>", "<domain type='qemu'>")
    expect_raises(Hotdish::Host::Error, /KVM/) { Hotdish::LocalHost::VmConfigXml.with_cpu_mode(qemu, "host-model") }
  end

  it "adds and removes the watchdog, and leaves the definition alone when nothing changes" do
    on = Hotdish::LocalHost::VmConfigXml.with_watchdog(kvm_xml, true)
    watchdog = XML.parse(on).xpath_node("/domain/devices/watchdog").not_nil!
    watchdog["model"].should eq("i6300esb")
    watchdog["action"].should eq("reset")
    Hotdish::LocalHost::VmConfigXml.with_watchdog(on, true).should eq(on)
    off = Hotdish::LocalHost::VmConfigXml.with_watchdog(on, false)
    XML.parse(off).xpath_node("/domain/devices/watchdog").should be_nil
    Hotdish::LocalHost::VmConfigXml.with_watchdog(kvm_xml, false).should eq(kvm_xml)
  end

  it "turns free page reporting on and off on the balloon, and leaves the definition alone when nothing changes" do
    Hotdish::LocalHost::VmConfigXml.read(kvm_xml).return_memory.should be_false
    on = Hotdish::LocalHost::VmConfigXml.with_return_memory(kvm_xml, true)
    balloons = XML.parse(on).xpath_nodes("/domain/devices/memballoon")
    balloons.size.should eq(1)
    balloons.first["freePageReporting"].should eq("on")
    Hotdish::LocalHost::VmConfigXml.read(on).return_memory.should be_true
    Hotdish::LocalHost::VmConfigXml.with_return_memory(on, true).should eq(on)
    off = Hotdish::LocalHost::VmConfigXml.with_return_memory(on, false)
    XML.parse(off).xpath_node("/domain/devices/memballoon").not_nil!["freePageReporting"]?.should be_nil
    Hotdish::LocalHost::VmConfigXml.with_return_memory(kvm_xml, false).should eq(kvm_xml)
  end

  it "adds a balloon with free page reporting when the VM has none" do
    bare = kvm_xml.gsub(/<memballoon.*?<\/memballoon>|<memballoon[^>]*\/>/m, "")
    XML.parse(bare).xpath_node("/domain/devices/memballoon").should be_nil
    Hotdish::LocalHost::VmConfigXml.with_return_memory(bare, false).should eq(bare)
    on = Hotdish::LocalHost::VmConfigXml.with_return_memory(bare, true)
    balloon = XML.parse(on).xpath_node("/domain/devices/memballoon").not_nil!
    balloon["model"].should eq("virtio")
    balloon["freePageReporting"].should eq("on")
    balloon.xpath_node("stats").not_nil!["period"].should eq("5")
  end
end

describe "Hotdish::LocalHost#vm_config" do
  it "reports the saved setup, what runs now and autostart" do
    live = kvm_xml.sub("<cpu mode='host-passthrough' check='none' migratable='on'/>", "<cpu mode='custom' match='exact' check='full'><model fallback='forbid'>EPYC</model></cpu>")
    harness = config_harness(kvm_xml, live)
    config = harness.host.vm_config("web01")
    config.saved.cpu_mode.should eq("host-passthrough")
    config.running.not_nil!.cpu_mode.should eq("custom")
    config.running.not_nil!.cpu_model.should eq("EPYC")
    config.autostart.should be_true
    config.kvm.should be_true
    Hotdish::VMs::Pending.diff(config).map(&.key).should eq(["cpu_mode"])
  end

  it "has no running setup for a VM that's off" do
    harness = config_harness(kvm_xml, nil, "shut off", autostart: false)
    config = harness.host.vm_config("web01")
    config.running.should be_nil
    config.autostart.should be_false
  end
end

describe "Hotdish::LocalHost#change_vm_config" do
  it "saves the CPU model and watchdog in one define and doesn't touch the running VM" do
    harness = config_harness(kvm_xml, nil)
    harness.host.change_vm_config("web01", Hotdish::HostTypes::VmConfigChange.new(cpu_mode: "host-model", watchdog: true))
    document = defined(harness)
    document.xpath_node("/domain/cpu").not_nil!["mode"].should eq("host-model")
    document.xpath_node("/domain/devices/watchdog").should_not be_nil
    harness.runner.calls.count { |call| call.args[2]? == "define" }.should eq(1)
    harness.runner.calls.none? { |call| call.args[2]?.in?("start", "shutdown", "destroy", "reboot") }.should be_true
  end

  it "sets autostart without redefining the VM" do
    harness = config_harness(kvm_xml, nil)
    harness.host.change_vm_config("web01", Hotdish::HostTypes::VmConfigChange.new(autostart: false))
    harness.runner.find("virsh", "-c", "qemu:///system", "autostart", "--disable", "web01").should_not be_nil
    harness.runner.find("virsh", "-c", "qemu:///system", "define", "/dev/stdin").should be_nil
    harness.host.change_vm_config("web01", Hotdish::HostTypes::VmConfigChange.new(autostart: true))
    harness.runner.find("virsh", "-c", "qemu:///system", "autostart", "web01").should_not be_nil
  end

  it "saves free page reporting on the balloon" do
    on = Hotdish::LocalHost::VmConfigXml.with_return_memory(kvm_xml, true)
    harness = config_harness(on, nil)
    harness.host.change_vm_config("web01", Hotdish::HostTypes::VmConfigChange.new(return_memory: false))
    defined(harness).xpath_node("/domain/devices/memballoon").not_nil!["freePageReporting"]?.should be_nil
  end

  it "says the host's libvirt is too old when it drops free page reporting" do
    harness = config_harness(kvm_xml, nil)
    expect_raises(Hotdish::Host::Error, /older than 6.9/) do
      harness.host.change_vm_config("web01", Hotdish::HostTypes::VmConfigChange.new(return_memory: true))
    end
    defined(harness).xpath_node("/domain/devices/memballoon").not_nil!["freePageReporting"].should eq("on")
  end

  it "doesn't redefine when the change matches what's saved" do
    harness = config_harness(kvm_xml, nil)
    harness.host.change_vm_config("web01", Hotdish::HostTypes::VmConfigChange.new(watchdog: false))
    harness.runner.find("virsh", "-c", "qemu:///system", "define", "/dev/stdin").should be_nil
  end
end
