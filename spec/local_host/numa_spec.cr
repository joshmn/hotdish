require "../spec_helper"
require "xml"
require "file_utils"
require "./support/harness"

private def numa_xml : String
  SpecSupport.fixture("local_host/dumpxml_tuning_old.xml")
end

private def two_nodes : Array(Hotdish::HostTypes::NumaNode)
  [
    Hotdish::HostTypes::NumaNode.new(0, "0-3,8-11", 64_000_i64),
    Hotdish::HostTypes::NumaNode.new(1, "4-7,12-15", 64_000_i64),
  ]
end

private def write_nodes(root : String) : Nil
  {0 => "0-3,8-11", 1 => "4-7,12-15"}.each do |id, cpus|
    dir = File.join(root, "devices", "system", "node", "node#{id}")
    Dir.mkdir_p(dir)
    File.write(File.join(dir, "cpulist"), "#{cpus}\n")
    File.write(File.join(dir, "meminfo"), "Node #{id} MemTotal:       65536000 kB\nNode #{id} MemFree:        1024 kB\n")
  end
  memory_only = File.join(root, "devices", "system", "node", "node2")
  Dir.mkdir_p(memory_only)
  File.write(File.join(memory_only, "cpulist"), "\n")
  File.write(File.join(root, "devices", "system", "node", "possible"), "0-2\n")
end

private def with_sys(& : String ->) : Nil
  root = File.join(Dir.tempdir, "hd-numa-#{Random.new.hex(4)}")
  begin
    write_nodes(root)
    yield root
  ensure
    FileUtils.rm_rf(root)
  end
end

private def setup(placement : Hotdish::HostTypes::CpuPlacement, vcpus : Int32 = 2) : Hotdish::HostTypes::VmSetup
  Hotdish::HostTypes::VmSetup.new(vcpus: vcpus, ram_mb: 2048_i64, cpu_mode: "host-model", placement: placement)
end

private def numa_harness(inactive : String) : SpecSupport::Harness
  harness = SpecSupport::Harness.new("running")
  harness.runner.handle do |command, args, _|
    next unless command == "virsh" && args[2]? == "dumpxml"
    SpecSupport::ScriptedRunner.result(inactive)
  end
  info = SpecSupport.fixture("local_host/dominfo_running.txt").sub("hdl-t3", "web01")
  harness.runner.on("virsh", "-c", "qemu:///system", "dominfo", "web01", stdout: info)
  harness
end

describe Hotdish::HostTypes::CpuList do
  it "reads libvirt cpu lists with ranges, singles and exclusions" do
    Hotdish::HostTypes::CpuList.parse("0-3,8").should eq(Set{0, 1, 2, 3, 8})
    Hotdish::HostTypes::CpuList.parse(" 0-3 , ^2 ").should eq(Set{0, 1, 3})
    Hotdish::HostTypes::CpuList.parse("5").should eq(Set{5})
  end

  it "refuses lists it can't read" do
    ["", "a-b", "3-1", "0-3,", "^1", "0-3,^1-2", "-1"].each do |text|
      Hotdish::HostTypes::CpuList.parse(text).should be_nil
    end
    Hotdish::HostTypes::CpuList.parse(nil).should be_nil
  end

  it "writes the shortest list" do
    Hotdish::HostTypes::CpuList.format([11, 0, 1, 2, 3, 8, 9, 10, 15]).should eq("0-3,8-11,15")
    Hotdish::HostTypes::CpuList.canonical("8-11,0,1,2,3").should eq("0-3,8-11")
  end
end

describe Hotdish::HostTypes::CpuPlacement do
  it "is on a node when every vCPU, QEMU and the memory are on it" do
    placement = Hotdish::HostTypes::CpuPlacement.new(cpuset: "8-11,0-3", emulator_pin: "0-3,8-11", memory_mode: "strict", memory_nodes: "0")
    setup(placement).numa_node(two_nodes).try(&.id).should eq(0)
    placement.strict?.should be_true
  end

  it "counts a vcpupin for every vCPU the way virsh vcpupin writes it" do
    pins = [Hotdish::HostTypes::VcpuPin.new(0, "4-7,12-15"), Hotdish::HostTypes::VcpuPin.new(1, "4-7,12-15")]
    placement = Hotdish::HostTypes::CpuPlacement.new(vcpu_pins: pins, memory_mode: "preferred", memory_nodes: "1")
    setup(placement).numa_node(two_nodes).try(&.id).should eq(1)
    setup(placement, vcpus: 3).numa_node(two_nodes).should be_nil
  end

  it "isn't on a node when part of it is somewhere else" do
    memory_free = Hotdish::HostTypes::CpuPlacement.new(cpuset: "0-3,8-11")
    setup(memory_free).numa_node(two_nodes).should be_nil
    other_memory = memory_free.copy_with(memory_nodes: "1", memory_mode: "strict")
    setup(other_memory).numa_node(two_nodes).should be_nil
    some_cores = Hotdish::HostTypes::CpuPlacement.new(cpuset: "0-3", memory_nodes: "0", memory_mode: "strict")
    setup(some_cores).numa_node(two_nodes).should be_nil
    one_by_one = Hotdish::HostTypes::CpuPlacement.new(vcpu_pins: [Hotdish::HostTypes::VcpuPin.new(0, "0"), Hotdish::HostTypes::VcpuPin.new(1, "1")], memory_nodes: "0", memory_mode: "strict")
    setup(one_by_one).numa_node(two_nodes).should be_nil
    stray_emulator = Hotdish::HostTypes::CpuPlacement.new(cpuset: "0-3,8-11", emulator_pin: "4", memory_nodes: "0", memory_mode: "strict")
    setup(stray_emulator).numa_node(two_nodes).should be_nil
    Hotdish::HostTypes::CpuPlacement.new(automatic: true).pinned?.should be_true
    Hotdish::HostTypes::CpuPlacement.new.pinned?.should be_false
  end

  it "compares the same pin written two ways as equal" do
    a = Hotdish::HostTypes::CpuPlacement.new(cpuset: "0-3,8-11", memory_nodes: "0")
    b = Hotdish::HostTypes::CpuPlacement.new(cpuset: "8,9,10,11,0-3", memory_mode: "strict", memory_nodes: "0")
    a.canonical.should eq(b.canonical)
  end
end

describe "Hotdish::LocalHost::HardwareProbe#numa_nodes" do
  it "reads each node's CPUs and memory and skips nodes without CPUs" do
    with_sys do |root|
      probe = Hotdish::LocalHost::HardwareProbe.new
      probe.sys_root = root
      nodes = probe.numa_nodes
      nodes.map(&.id).should eq([0, 1])
      nodes[0].cpus.should eq("0-3,8-11")
      nodes[0].cpu_count.should eq(8)
      nodes[1].memory_mb.should eq(64_000)
    end
  end

  it "has no nodes when the kernel shows none" do
    probe = Hotdish::LocalHost::HardwareProbe.new
    probe.sys_root = "/nonexistent-hd"
    probe.numa_nodes.should be_empty
  end
end

describe "Hotdish::LocalHost::VmConfigXml CPU placement" do
  it "reads a pin set by hand with virsh" do
    xml = numa_xml.sub("<vcpu placement='static'>2</vcpu>", "<vcpu placement='static' cpuset='0-3,8-11'>2</vcpu><cputune><shares>200</shares><vcpupin vcpu='0' cpuset='0-3,8-11'/><emulatorpin cpuset='0-3,8-11'/></cputune><numatune><memory mode='strict' nodeset='0'/></numatune>")
    placement = Hotdish::LocalHost::VmConfigXml.read(xml).placement
    placement.cpuset.should eq("0-3,8-11")
    placement.vcpu_pins.should eq([Hotdish::HostTypes::VcpuPin.new(0, "0-3,8-11")])
    placement.emulator_pin.should eq("0-3,8-11")
    placement.memory_mode.should eq("strict")
    placement.memory_nodes.should eq("0")
    Hotdish::LocalHost::VmConfigXml.read(xml).numa_node(two_nodes).try(&.id).should eq(0)
  end

  it "reads numad placement as automatic" do
    xml = numa_xml.sub("<vcpu placement='static'>2</vcpu>", "<vcpu placement='auto'>2</vcpu>")
    Hotdish::LocalHost::VmConfigXml.read(xml).placement.automatic.should be_true
    Hotdish::LocalHost::VmConfigXml.read(numa_xml).placement.pinned?.should be_false
  end

  it "pins to a node and keeps the CPU weight" do
    xml = numa_xml.sub("<vcpu placement='static'>2</vcpu>", "<vcpu placement='static'>2</vcpu><cputune><shares>200</shares></cputune>")
    pinned = Hotdish::LocalHost::VmConfigXml.with_numa(xml, Hotdish::HostTypes::NumaPin.new(1, false), two_nodes)
    document = XML.parse(pinned)
    document.xpath_node("/domain/vcpu").not_nil!["cpuset"].should eq("4-7,12-15")
    document.xpath_node("/domain/cputune/shares").not_nil!.content.should eq("200")
    document.xpath_node("/domain/cputune/emulatorpin").not_nil!["cpuset"].should eq("4-7,12-15")
    document.xpath_node("/domain/numatune/memory").not_nil!["mode"].should eq("preferred")
    document.xpath_node("/domain/numatune/memory").not_nil!["nodeset"].should eq("1")
    document.xpath_nodes("/domain/cputune").size.should eq(1)
    Hotdish::LocalHost::VmConfigXml.read(pinned).numa_node(two_nodes).try(&.id).should eq(1)
  end

  it "replaces a hand-made pin and clears every trace of it for any CPU" do
    hand = numa_xml.sub("<vcpu placement='static'>2</vcpu>", "<vcpu placement='auto' cpuset='0'>2</vcpu><cputune><shares>200</shares><vcpupin vcpu='0' cpuset='0'/><vcpupin vcpu='1' cpuset='1'/><emulatorpin cpuset='2'/></cputune><numatune><memory mode='interleave' nodeset='0-1'/></numatune>")
    moved = Hotdish::LocalHost::VmConfigXml.with_numa(hand, Hotdish::HostTypes::NumaPin.new(0, true), two_nodes)
    document = XML.parse(moved)
    document.xpath_nodes("/domain/cputune/vcpupin").should be_empty
    document.xpath_node("/domain/vcpu").not_nil!["placement"].should eq("static")
    document.xpath_node("/domain/numatune/memory").not_nil!["mode"].should eq("strict")
    cleared = XML.parse(Hotdish::LocalHost::VmConfigXml.with_numa(hand, Hotdish::HostTypes::NumaPin.new, two_nodes))
    cleared.xpath_node("/domain/vcpu").not_nil!["cpuset"]?.should be_nil
    cleared.xpath_node("/domain/vcpu").not_nil!["placement"].should eq("static")
    cleared.xpath_nodes("/domain/cputune/vcpupin").should be_empty
    cleared.xpath_node("/domain/cputune/emulatorpin").should be_nil
    cleared.xpath_node("/domain/cputune/shares").not_nil!.content.should eq("200")
    cleared.xpath_node("/domain/numatune").should be_nil
  end

  it "refuses a node the host doesn't have" do
    expect_raises(Hotdish::Host::Error, /no NUMA node 3/) do
      Hotdish::LocalHost::VmConfigXml.with_numa(numa_xml, Hotdish::HostTypes::NumaPin.new(3, false), two_nodes)
    end
  end
end

describe "Hotdish::LocalHost NUMA settings" do
  it "reports the host's nodes and saves a pin in one define" do
    with_sys do |root|
      harness = numa_harness(numa_xml)
      harness.host.hardware_probe.sys_root = root
      harness.host.vm_config("web01").numa_nodes.not_nil!.map(&.id).should eq([0, 1])
      harness.host.change_vm_config("web01", Hotdish::HostTypes::VmConfigChange.new(numa: Hotdish::HostTypes::NumaPin.new(1, true)))
      call = harness.runner.find("virsh", "-c", "qemu:///system", "define", "/dev/stdin").not_nil!
      document = XML.parse(call.input.not_nil!)
      document.xpath_node("/domain/vcpu").not_nil!["cpuset"].should eq("4-7,12-15")
      document.xpath_node("/domain/numatune/memory").not_nil!["nodeset"].should eq("1")
      harness.runner.calls.count { |entry| entry.args[2]? == "define" }.should eq(1)
    end
  end

  it "passes the pin to virt-install" do
    spec = SpecSupport::Builders.spec(arch: "amd64", virt_type: "kvm").copy_with(numa: Hotdish::HostTypes::NumaPin.new(0, true))
    args = Hotdish::LocalHost::VirtInstall.args(spec, "kvm", "/d.qcow2", "/s.iso", "/c.log", two_nodes[0])
    args.should contain("./vcpu/@cpuset=0-3,8-11")
    args.should contain("./cputune/emulatorpin/@cpuset=0-3,8-11")
    args.should contain("./numatune/memory/@mode=strict")
    args.should contain("./numatune/memory/@nodeset=0")
    Hotdish::LocalHost::VirtInstall.args(spec, "kvm", "/d.qcow2", "/s.iso", "/c.log").none?(&.includes?("numatune")).should be_true
  end
end
