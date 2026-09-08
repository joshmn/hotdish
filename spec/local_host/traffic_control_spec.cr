require "xml"
require "../spec_helper"
require "./support/harness"
require "../../src/hotdish/local_host/move"

private def without(*names : String) : Nil
  Hotdish::TrafficControl.probe = ->(name : String) { !names.includes?(name) }
end

private def reset_probe : Nil
  Hotdish::TrafficControl.probe = ->(name : String) { Hotdish::TrafficControl.loadable?(name) }
end

private def limits(net_in : Int32 = 0, net_out : Int32 = 0) : Hotdish::HostTypes::VmLimits
  Hotdish::HostTypes::VmLimits.new(disk_read_mbps: 50, net_in_mbit: net_in, net_out_mbit: net_out)
end

private def tuned : String
  SpecSupport.fixture("backups/domain_tuned.xml")
end

private def options : Hotdish::Backups::DomainXml::Options
  Hotdish::Backups::DomainXml::Options.new(
    name: "web02", mac: "52:54:00:11:22:33", disk_path: "/d.qcow2", console_log: "/c.log", vcpus: 2, ram_mb: 2048_i64,
    interface: Hotdish::Backups::DomainXml::Interface.new("bridge", "br0")
  )
end

describe Hotdish::TrafficControl do
  after_each { reset_probe }

  it "checks the modules libvirt needs for each direction" do
    without("act_police")
    support = Hotdish::TrafficControl.check
    support.inbound.should be_true
    support.outbound.should be_false
    support.missing.should eq(["act_police"])
    without("sch_htb", "cls_u32")
    support = Hotdish::TrafficControl.check
    support.inbound.should be_false
    support.outbound.should be_false
    support.missing.should eq(["sch_htb", "cls_u32"])
  end

  it "asks modprobe without loading anything, which also finds modules built into the kernel" do
    harness = SpecSupport::Harness.new
    Hotdish::TrafficControl.loadable?("act_police")
    harness.runner.commands.should contain("modprobe -n -q act_police")
  end

  it "says which speed can't be limited and why" do
    support = Hotdish::HostTypes::Shaping.new(inbound: true, outbound: false, missing: ["act_police"])
    support.problem("rack", limits(net_in: 100)).should be_nil
    support.problem("rack", limits(net_out: 100)).should eq("rack can't limit upload speed, its kernel is missing act_police")
    limits(net_in: 100, net_out: 50).within(support).should eq(limits(net_in: 100))
  end

  it "refuses network limits the kernel can't enforce before touching the VM" do
    without("act_police")
    harness = SpecSupport::Harness.new("shut off")
    expect_raises(Hotdish::Host::Error, "local can't limit upload speed, its kernel is missing act_police. Set that limit to 0. Disk limits still work") do
      harness.host.set_vm_limits("web01", "52:54:00:aa:bb:10", limits(net_out: 50))
    end
    harness.runner.commands.none? { |line| line.includes?("blkdeviotune") || line.includes?("domiftune") }.should be_true
    harness.host.set_vm_limits("web01", "52:54:00:aa:bb:10", limits(net_in: 50))
    harness.runner.commands.any?(&.includes?("domiftune")).should be_true
  end

  it "refuses to create a VM with limits the kernel can't enforce before running virt-install" do
    without("act_police")
    harness = SpecSupport::Harness.new
    spec = SpecSupport::Builders.spec.copy_with(limits: limits(net_out: 50))
    expect_raises(Hotdish::Host::Error, /can't limit upload speed/) { harness.host.provision(spec, harness.reporter) }
    harness.runner.ran?("virt-install").should be_false
  end

  it "leaves out of a restored or moved definition the limit the kernel can't enforce, and says so" do
    without("act_police")
    lines = [] of String
    fitted = Hotdish::TrafficControl.fit(options, tuned, "web02") { |line| lines << line }
    xml = XML.parse(Hotdish::Backups::DomainXml.rewrite(tuned, fitted))
    xml.xpath_node("//bandwidth/inbound").should_not be_nil
    xml.xpath_node("//bandwidth/outbound").should be_nil
    xml.xpath_node("//iotune").should_not be_nil
    lines.should eq(["left out web02's upload speed limit, this host's kernel can't enforce it (missing act_police). The VM wouldn't start with it. Disk limits are kept."])
  end

  it "keeps every limit and says nothing when the kernel has what it needs" do
    Hotdish::TrafficControl.probe = ->(_name : String) { true }
    lines = [] of String
    fitted = Hotdish::TrafficControl.fit(options, tuned, "web02") { |line| lines << line }
    Hotdish::Backups::DomainXml.dropped_bandwidth(tuned, fitted).should be_empty
    lines.should be_empty
  end

  it "doesn't check the kernel for a VM without network limits" do
    calls = 0
    Hotdish::TrafficControl.probe = ->(_name : String) { calls += 1; false }
    plain = tuned.sub(/<bandwidth>.*?<\/bandwidth>/m, "")
    Hotdish::TrafficControl.fit(options, plain, "web02") { |_line| }.should eq(options)
    calls.should eq(0)
  end
end
