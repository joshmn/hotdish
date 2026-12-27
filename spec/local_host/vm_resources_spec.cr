require "../spec_helper"
require "./support/harness"

private def topology_harness(extra : String = "", state : String = "running") : SpecSupport::Harness
  harness = SpecSupport::Harness.new(state)
  xml = SpecSupport.fixture("local_host/dumpxml_tuning_old.xml")
    .sub("<vcpu placement='static'>2</vcpu>", "<vcpu placement='static' cpuset='0-7' current='2'>4</vcpu>#{extra}")
    .sub("<cpu mode='host-passthrough' check='none' migratable='on'/>", <<-XML)
      <cpu mode='host-passthrough' check='none' migratable='on'>
        <topology sockets='1' dies='1' cores='2' threads='2'/>
        <feature policy='disable' name='vmx'/>
      </cpu>
      XML
  harness.runner.on("virsh", "-c", "qemu:///system", "dumpxml", "--inactive", "web01", stdout: xml)
  harness
end

private def resized_domain(harness : SpecSupport::Harness) : XML::Node
  harness.runner.ran?("virsh", "-c", "qemu:///system", "setvcpus").should be_false
  calls = harness.runner.calls.select { |call| call.args[2]? == "define" }
  calls.size.should eq(1)
  calls.first.args.should eq(["-c", "qemu:///system", "define", "/dev/stdin"])
  XML.parse(calls.first.input.should_not be_nil)
end

private def hotplug_xml : String
  <<-XML
    <vcpus>
      <vcpu id='0' enabled='yes' hotpluggable='no' order='1'/>
      <vcpu id='1' enabled='yes' hotpluggable='no' order='2'/>
      <vcpu id='2' enabled='no' hotpluggable='yes'/>
      <vcpu id='3' enabled='no' hotpluggable='yes'/>
    </vcpus>
    <cputune>
      <vcpupin vcpu='0' cpuset='1'/>
      <vcpupin vcpu='3' cpuset='4'/>
    </cputune>
    XML
end

describe Hotdish::LocalHost::VMResources do
  it "grows the saved count and topology together without changing placement or CPU features" do
    harness = topology_harness
    harness.host.set_resources("web01", 6, nil)
    harness.runner.calls.first.args.should eq(["-c", "qemu:///system", "dumpxml", "--inactive", "web01", "--security-info"])
    document = resized_domain(harness)
    document.xpath_string("string(/domain/vcpu)").should eq("6")
    document.xpath_node("/domain/vcpu/@current").should be_nil
    document.xpath_string("string(/domain/vcpu/@cpuset)").should eq("0-7")
    document.xpath_string("string(/domain/cpu/topology/@cores)").should eq("3")
    document.xpath_string("string(/domain/cpu/topology/@threads)").should eq("2")
    document.xpath_string("string(/domain/cpu/@mode)").should eq("host-passthrough")
    document.xpath_string("string(/domain/cpu/feature[@name='vmx']/@policy)").should eq("disable")
    document.xpath_string("string(/domain/uuid)").should eq("a0916f9c-947b-4d33-92ca-299ca7b9e78b")
    harness.runner.commands.select(&.includes?("schedinfo")).should eq([
      "virsh -c qemu:///system schedinfo web01 --config --set cpu_shares=600",
      "virsh -c qemu:///system schedinfo web01 --live --set cpu_shares=600",
    ])
  end

  it "accounts for sockets, dies and clusters when calculating cores per cluster" do
    harness = SpecSupport::Harness.new
    xml = "<domain><vcpu>8</vcpu><cpu><topology sockets='2' dies='2' clusters='2' cores='1' threads='1'/></cpu></domain>"
    harness.runner.on("virsh", "-c", "qemu:///system", "dumpxml", "--inactive", "web01", stdout: xml)
    harness.host.set_resources("web01", 16, nil)
    document = resized_domain(harness)
    document.xpath_string("string(/domain/cpu/topology/@cores)").should eq("2")
    document.xpath_string("string(/domain/cpu/topology/@clusters)").should eq("2")
  end

  it "lets libvirt choose a layout when a smaller count cannot fit the existing threads" do
    harness = topology_harness(state: "shut off")
    harness.host.set_resources("web01", 1, 1024_i64)
    document = resized_domain(harness)
    document.xpath_string("string(/domain/vcpu)").should eq("1")
    document.xpath_node("/domain/vcpu/@current").should be_nil
    document.xpath_node("/domain/cpu/topology").should be_nil
    document.xpath_string("string(/domain/cpu/feature/@name)").should eq("vmx")
    harness.runner.commands.should contain("virsh -c qemu:///system setmem web01 1048576 --config")
    harness.runner.commands.none?(&.includes?("--live")).should be_true
  end

  it "enables every requested vCPU while keeping the existing hotplug settings" do
    harness = topology_harness(hotplug_xml)
    harness.host.set_resources("web01", 6, nil)
    document = resized_domain(harness)
    entries = document.xpath_nodes("/domain/vcpus/vcpu[@enabled='yes']")
    entries.map(&.["id"]).should eq(%w[0 1 2 3 4 5])
    entries.map(&.["order"]).should eq(%w[1 2 3 4 5 6])
    entries.map(&.["hotpluggable"]).should eq(%w[no no yes yes yes yes])
  end

  it "removes only the entries and pins for vCPUs beyond the new maximum" do
    harness = topology_harness(hotplug_xml)
    harness.host.set_resources("web01", 2, nil)
    document = resized_domain(harness)
    document.xpath_nodes("/domain/vcpus/vcpu").map(&.["id"]).should eq(%w[0 1])
    document.xpath_nodes("/domain/cputune/vcpupin").map(&.["vcpu"]).should eq(["0"])
    document.xpath_string("string(/domain/cpu/topology/@cores)").should eq("1")
  end

  it "keeps the topology when only the enabled count changes" do
    harness = topology_harness
    harness.host.set_resources("web01", 4, nil)
    harness.runner.ran?("virsh", "-c", "qemu:///system", "define").should be_false
    harness.runner.commands.select(&.includes?("setvcpus")).should eq(["virsh -c qemu:///system setvcpus web01 4 --config"])
  end

  it "stops before changing CPU weight or memory if libvirt refuses the definition" do
    harness = topology_harness
    harness.runner.on("virsh", "-c", "qemu:///system", "define", stderr: "error: invalid definition", exit_code: 1)
    expect_raises(Hotdish::Host::Error, /invalid definition/) { harness.host.set_resources("web01", 1, 4096_i64) }
    harness.runner.calls.map(&.args[2]).should eq(["dumpxml", "define"])
  end
end
