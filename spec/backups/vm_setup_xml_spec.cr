require "../spec_helper"
require "xml"
require "../../src/hotdish/backups/backup_xml"

private def tuned : String
  SpecSupport.fixture("backups/domain_tuned.xml")
end

private def restored(source : String = tuned) : XML::Node
  options = Hotdish::Backups::DomainXml::Options.new(
    name: "web02", mac: "52:54:00:11:22:33", disk_path: "/var/lib/hotdish/host/disks/web02.qcow2",
    console_log: "/var/lib/hotdish/host/console/web02.log", vcpus: 4, ram_mb: 4096_i64,
    interface: Hotdish::Backups::DomainXml::Interface.new("bridge", "br0", "10.77.0.20")
  )
  XML.parse(Hotdish::Backups::DomainXml.rewrite(source, options))
end

describe "restoring a VM keeps how it was set up" do
  it "keeps discard and zero detection on the disk" do
    driver = restored.xpath_node("/domain/devices/disk/driver").not_nil!
    driver["discard"].should eq("unmap")
    driver["detect_zeroes"].should eq("unmap")
  end

  it "keeps the virtio random number device" do
    rng = restored.xpath_node("/domain/devices/rng").not_nil!
    rng["model"].should eq("virtio")
    rng.xpath_node("backend").not_nil!.content.should eq("/dev/urandom")
  end

  it "keeps the CPU weight and sizes it for the restored vCPU count" do
    restored.xpath_node("/domain/cputune/shares").not_nil!.content.should eq("400")
    restored.xpath_nodes("/domain/cputune/*").map(&.name).should eq(["shares"])
  end

  it "doesn't add a CPU weight to a VM that never had one" do
    restored(tuned.sub(/<cputune>.*?<\/cputune>/m, "")).xpath_node("/domain/cputune").should be_nil
  end

  it "keeps the disk speed limits and drops anything else in iotune" do
    iotune = restored.xpath_node("/domain/devices/disk/iotune").not_nil!
    iotune.children.select(&.element?).map { |node| {node.name, node.content} }.should eq([
      {"read_bytes_sec", "50000000"}, {"write_bytes_sec", "20000000"}, {"read_iops_sec", "2000"}, {"write_iops_sec", "500"},
    ])
  end

  it "keeps the network limits on the new interface" do
    bandwidth = restored.xpath_node("/domain/devices/interface/bandwidth").not_nil!
    inbound = bandwidth.xpath_node("inbound").not_nil!
    inbound["average"].should eq("12207")
    inbound["burst"].should eq("97656")
    outbound = bandwidth.xpath_node("outbound").not_nil!
    outbound["average"].should eq("6103")
    outbound["peak"].should eq("9999")
    outbound["floor"]?.should be_nil
    restored.xpath_node("/domain/devices/interface/mac").not_nil!["address"].should eq("52:54:00:11:22:33")
  end

  it "leaves out limits a VM never had" do
    plain = tuned.sub(/<iotune>.*?<\/iotune>/m, "").sub(/<bandwidth>.*?<\/bandwidth>/m, "")
    restored(plain).xpath_node("//iotune").should be_nil
    restored(plain).xpath_node("//bandwidth").should be_nil
  end

  it "doesn't add discard to a VM that never had it" do
    driver = restored(tuned.gsub(" discard='unmap' detect_zeroes='unmap'", "")).xpath_node("/domain/devices/disk/driver").not_nil!
    driver["discard"]?.should be_nil
  end

  it "keeps the watchdog, the panic device and restart on crash" do
    xml = restored
    watchdog = xml.xpath_node("/domain/devices/watchdog").not_nil!
    watchdog["model"].should eq("i6300esb")
    watchdog["action"].should eq("reset")
    watchdog.xpath_node("alias").should be_nil
    xml.xpath_node("/domain/devices/panic").not_nil!["model"].should eq("isa")
    xml.xpath_node("/domain/on_crash").not_nil!.content.should eq("restart")
  end

  it "keeps an arm64 pvpanic device and drops panic models it doesn't know" do
    restored(tuned.sub("<panic model='isa'>", "<panic model='pvpanic'>")).xpath_node("/domain/devices/panic").not_nil!["model"].should eq("pvpanic")
    restored(tuned.sub("<panic model='isa'>", "<panic model='hyperv'>")).xpath_node("/domain/devices/panic").should be_nil
  end

  it "doesn't add crash devices to a VM that never had them" do
    plain = tuned.sub(/<watchdog.*?<\/watchdog>/m, "").sub(/<panic.*?<\/panic>/m, "")
    restored(plain).xpath_node("//watchdog").should be_nil
    restored(plain).xpath_node("//panic").should be_nil
  end
end
