require "../spec_helper"
require "xml"
require "./support/harness"

private def old_xml : String
  SpecSupport.fixture("local_host/dumpxml_tuning_old.xml")
end

private def tuned_xml : String
  Hotdish::LocalHost::Tuning.upgrade(old_xml)
end

private def full_xml : String
  tuned_xml.sub(%(<vcpu placement="static">2</vcpu>), %(<vcpu placement="static">2</vcpu><cputune><shares>200</shares></cputune>))
end

private def tuning_harness(inactive : String, live : String?, state : String = "running") : SpecSupport::Harness
  harness = SpecSupport::Harness.new(state)
  harness.runner.handle do |command, args, _|
    next unless command == "virsh" && args[2]? == "dumpxml"
    text = args[3]? == "--inactive" ? inactive : (live || inactive)
    SpecSupport::ScriptedRunner.result(text)
  end
  harness
end

private def defined_xml(harness : SpecSupport::Harness) : XML::Node
  call = harness.runner.find("virsh", "-c", "qemu:///system", "define", "/dev/stdin").not_nil!
  XML.parse(call.input.not_nil!)
end

describe Hotdish::LocalHost::Tuning do
  it "sees an older VM without discard" do
    features = Hotdish::LocalHost::Tuning.features(old_xml, nil)
    features.discard.should be_false
    features.complete?.should be_false
    features.pending_restart.should be_false
  end

  it "turns on discard and zero detection on the main disk only" do
    document = XML.parse(tuned_xml)
    driver = document.xpath_node("/domain/devices/disk[@device='disk']/driver").not_nil!
    driver["discard"].should eq("unmap")
    driver["detect_zeroes"].should eq("unmap")
    driver["type"].should eq("qcow2")
    document.xpath_node("/domain/devices/disk/source").not_nil!["file"].should eq("/var/lib/hotdish/host/disks/web01.qcow2")
    Hotdish::LocalHost::Tuning.features(tuned_xml, nil).discard.should be_true
  end

  it "adds a virtio random number device backed by /dev/urandom once" do
    document = XML.parse(tuned_xml)
    rngs = document.xpath_nodes("/domain/devices/rng")
    rngs.size.should eq(1)
    rngs.first["model"].should eq("virtio")
    rngs.first.xpath_node("backend").not_nil!["model"].should eq("random")
    rngs.first.xpath_node("backend").not_nil!.content.should eq("/dev/urandom")
    XML.parse(Hotdish::LocalHost::Tuning.upgrade(tuned_xml)).xpath_nodes("/domain/devices/rng").size.should eq(1)
    Hotdish::LocalHost::Tuning.features(old_xml, nil).rng.should be_false
    Hotdish::LocalHost::Tuning.features(tuned_xml, nil).rng.should be_true
  end

  it "keeps every device the VM already had" do
    before = XML.parse(old_xml).xpath_nodes("/domain/devices/*").map(&.name)
    after = XML.parse(tuned_xml).xpath_nodes("/domain/devices/*").map(&.name)
    (before - after).should be_empty
    XML.parse(tuned_xml).xpath_node("/domain/devices/interface/filterref").not_nil!["filter"].should eq("clean-traffic")
  end

  it "says a restart is pending when only the saved setup has it" do
    features = Hotdish::LocalHost::Tuning.features(tuned_xml, old_xml)
    features.running.should be_true
    features.pending_restart.should be_true
    Hotdish::LocalHost::Tuning.features(tuned_xml, tuned_xml).pending_restart.should be_false
  end

  it "refuses something that isn't a domain" do
    expect_raises(Hotdish::Host::Error, /isn't readable/) do
      Hotdish::LocalHost::Tuning.features("<network/>", nil)
    end
  end
end

describe "CPU weight" do
  it "gives 100 per vCPU and stays inside cgroup v2's cpu.weight range" do
    Hotdish::HostTypes.cpu_shares(1).should eq(100)
    Hotdish::HostTypes.cpu_shares(4).should eq(400)
    Hotdish::HostTypes.cpu_shares(0).should eq(100)
    Hotdish::HostTypes.cpu_shares(256).should eq(10_000)
  end

  it "puts the weight on new VMs at create" do
    args = Hotdish::LocalHost::VirtInstall.args(SpecSupport::Builders.spec(arch: "amd64", virt_type: "kvm"), "kvm", "/d.qcow2", "/s.iso", "/c.log")
    args[args.index("--xml").not_nil! + 1].should eq("./cputune/shares=200")
  end

  it "follows the vCPU count on a running VM, saved and live" do
    harness = tuning_harness(old_xml, old_xml)
    harness.host.set_resources("web01", 4, nil)
    harness.runner.commands.select(&.includes?("schedinfo")).should eq([
      "virsh -c qemu:///system schedinfo web01 --config --set cpu_shares=400",
      "virsh -c qemu:///system schedinfo web01 --live --set cpu_shares=400",
    ])
  end

  it "only saves it on a stopped VM" do
    harness = tuning_harness(old_xml, nil, "shut off")
    harness.host.set_resources("web01", 3, nil)
    harness.runner.commands.select(&.includes?("schedinfo")).should eq(["virsh -c qemu:///system schedinfo web01 --config --set cpu_shares=300"])
  end

  it "leaves the weight alone when only RAM changes" do
    harness = tuning_harness(old_xml, old_xml)
    harness.host.set_resources("web01", nil, 4096_i64)
    harness.runner.commands.none?(&.includes?("schedinfo")).should be_true
  end

  it "reads the weight from the saved setup" do
    Hotdish::LocalHost::Tuning.features(old_xml, nil).cpu_weight.should be_false
    with_weight = old_xml.sub("<vcpu placement='static'>2</vcpu>", "<vcpu placement='static'>2</vcpu><cputune><shares>200</shares></cputune>")
    Hotdish::LocalHost::Tuning.features(with_weight, nil).cpu_weight.should be_true
  end
end

describe "Hotdish::LocalHost#enable_vm_features" do
  it "sets the CPU weight for an older VM right away" do
    harness = tuning_harness(old_xml, old_xml)
    harness.host.enable_vm_features("web01")
    harness.runner.commands.select(&.includes?("schedinfo")).should eq([
      "virsh -c qemu:///system schedinfo web01 --config --set cpu_shares=200",
      "virsh -c qemu:///system schedinfo web01 --live --set cpu_shares=200",
    ])
  end

  it "saves the new setup with virsh define and never restarts the VM" do
    harness = tuning_harness(old_xml, old_xml)
    features = harness.host.enable_vm_features("web01")
    defined_xml(harness).xpath_node("/domain/devices/disk[@device='disk']/driver").not_nil!["discard"].should eq("unmap")
    harness.runner.ran?("virsh", "-c", "qemu:///system", "destroy").should be_false
    harness.runner.ran?("virsh", "-c", "qemu:///system", "shutdown").should be_false
    harness.runner.ran?("virsh", "-c", "qemu:///system", "reboot").should be_false
    features.running.should be_true
  end

  it "doesn't define anything when the VM already has everything" do
    full_xml.should contain("<shares>200</shares>")
    harness = tuning_harness(full_xml, full_xml)
    harness.host.enable_vm_features("web01").complete?.should be_true
    harness.runner.ran?("virsh", "-c", "qemu:///system", "define").should be_false
    harness.runner.ran?("virsh", "-c", "qemu:///system", "schedinfo").should be_false
  end

  it "reads a stopped VM from its saved setup only" do
    harness = tuning_harness(tuned_xml, nil, "shut off")
    features = harness.host.vm_features("web01")
    features.running.should be_false
    features.pending_restart.should be_false
    features.discard.should be_true
  end

  it "counts the current vcpus, not the maximum, when a VM runs fewer than it could" do
    xml = old_xml.sub("<vcpu placement='static'>2</vcpu>", "<vcpu placement='static' current='1'>4</vcpu>")
    Hotdish::LocalHost::Tuning.vcpus(xml).should eq(1)
    Hotdish::LocalHost::Tuning.vcpus(old_xml).should eq(2)
  end
end
