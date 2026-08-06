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

  it "doesn't add discard to a VM that never had it" do
    driver = restored(tuned.gsub(" discard='unmap' detect_zeroes='unmap'", "")).xpath_node("/domain/devices/disk/driver").not_nil!
    driver["discard"]?.should be_nil
  end
end
