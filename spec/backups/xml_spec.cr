require "../spec_helper"
require "../../src/hotdish/backups/backup_xml"

describe Hotdish::Backups::DomainXml do
  describe "disks" do
    it "lists disks and finds the primary one" do
      xml = SpecSupport.fixture("backups/domain_live.xml")
      disks = Hotdish::Backups::DomainXml.disks(xml)
      disks.map(&.target).should eq(["vda", "sda"])
      disks.map(&.device).should eq(["disk", "cdrom"])
      primary = Hotdish::Backups::DomainXml.primary_disk(xml, "/var/lib/hotdish/host/disks/web01.qcow2")
      primary.target.should eq("vda")
      primary.source.should eq("/var/lib/hotdish/host/disks/web01.qcow2")
    end

    it "raises on broken xml" do
      expect_raises(Hotdish::Backups::Error) { Hotdish::Backups::DomainXml.disks("<domain") }
    end

    it "raises when there is no disk" do
      expect_raises(Hotdish::Backups::Error, /no disk/) { Hotdish::Backups::DomainXml.primary_disk("<domain><devices/></domain>") }
    end
  end

  describe "rewrite" do
    options = ->(interface : Hotdish::Backups::DomainXml::Interface) do
      Hotdish::Backups::DomainXml::Options.new(
        name: "web02", mac: "52:54:00:11:22:33", disk_path: "/var/lib/hotdish/host/disks/web02.qcow2",
        console_log: "/var/lib/hotdish/host/console/web02.log", vcpus: 4, ram_mb: 4096_i64,
        interface: interface, nvram_path: "/var/lib/libvirt/qemu/nvram/web02_VARS.fd"
      )
    end

    it "makes a new domain out of a live dump" do
      interface = Hotdish::Backups::DomainXml::Interface.new("bridge", "br1", "192.168.10.99")
      result = Hotdish::Backups::DomainXml.rewrite(SpecSupport.fixture("backups/domain_live.xml"), options.call(interface))
      doc = XML.parse(result)
      doc.xpath_string("string(/domain/name)").should eq("web02")
      doc.xpath_node("/domain/uuid").should be_nil
      doc.xpath_node("/domain/metadata").should be_nil
      doc.xpath_node("/domain").not_nil!["id"]?.should be_nil
      doc.xpath_node("/domain").not_nil!["type"].should eq("kvm")
      doc.xpath_string("string(/domain/memory)").should eq("4096")
      doc.xpath_node("/domain/memory").not_nil!["unit"].should eq("MiB")
      doc.xpath_string("string(/domain/currentMemory)").should eq("4096")
      doc.xpath_string("string(/domain/vcpu)").should eq("4")
      doc.xpath_node("/domain/seclabel").should be_nil

      disks = doc.xpath_nodes("/domain/devices/disk")
      disks.size.should eq(1)
      disks.first.xpath_node("source").not_nil!["file"].should eq("/var/lib/hotdish/host/disks/web02.qcow2")
      disks.first.xpath_node("source").not_nil!["index"]?.should be_nil
      disks.first.xpath_node("target").not_nil!["dev"].should eq("vda")
      disks.first.xpath_node("driver").not_nil!["discard"].should eq("unmap")
      disks.first.xpath_node("backingStore").should be_nil
      disks.first.xpath_node("alias").should be_nil
      disks.first.xpath_node("address").not_nil!["bus"].should eq("0x04")

      interfaces = doc.xpath_nodes("/domain/devices/interface")
      interfaces.size.should eq(1)
      iface = interfaces.first
      iface["type"].should eq("bridge")
      iface.xpath_node("mac").not_nil!["address"].should eq("52:54:00:11:22:33")
      iface.xpath_node("source").not_nil!["bridge"].should eq("br1")
      iface.xpath_node("target").should be_nil
      iface.xpath_node("model").not_nil!["type"].should eq("virtio")
      iface.xpath_node("filterref").not_nil!["filter"].should eq("clean-traffic")
      iface.xpath_node("filterref/parameter").not_nil!["value"].should eq("192.168.10.99")
      iface.xpath_node("address").not_nil!["bus"].should eq("0x01")

      doc.xpath_node("/domain/devices/serial/log").not_nil!["file"].should eq("/var/lib/hotdish/host/console/web02.log")
      doc.xpath_node("/domain/devices/serial/source").should be_nil
      doc.xpath_node("/domain/devices/console/source").should be_nil
      doc.xpath_node("/domain/devices/channel/source").should be_nil
      doc.xpath_node("/domain/devices/channel/target").not_nil!["name"].should eq("org.qemu.guest_agent.0")
      doc.xpath_node("/domain/devices/graphics").not_nil!["port"]?.should be_nil
      doc.xpath_node("/domain/devices/graphics").not_nil!["autoport"].should eq("yes")
      doc.xpath_node("/domain/devices/rng/backend").try(&.content).should eq("/dev/urandom")
      doc.xpath_node("/domain/clock/timer[@name='pit']").not_nil!["tickpolicy"].should eq("delay")
      result.should_not contain("5f1c3a8e")
      result.should_not contain("52:54:00:ab:12:34")
      result.should_not contain("vnet3")
      result.should_not contain("web01")
      result.should_not contain("seed.iso")
    end

    it "points a drill at an isolated network with no filter" do
      interface = Hotdish::Backups::DomainXml::Interface.new("network", "hotdish-drill")
      result = Hotdish::Backups::DomainXml.rewrite(SpecSupport.fixture("backups/domain_live.xml"), options.call(interface))
      doc = XML.parse(result)
      iface = doc.xpath_node("/domain/devices/interface").not_nil!
      iface["type"].should eq("network")
      iface.xpath_node("source").not_nil!["network"].should eq("hotdish-drill")
      iface.xpath_node("filterref").should be_nil
    end

    it "rewrites the nvram path and drops the current vcpu count" do
      interface = Hotdish::Backups::DomainXml::Interface.new("bridge", "br0", "10.0.0.5")
      result = Hotdish::Backups::DomainXml.rewrite(SpecSupport.fixture("backups/domain_uefi.xml"), options.call(interface))
      doc = XML.parse(result)
      nvram = doc.xpath_node("/domain/os/nvram").not_nil!
      nvram.content.should eq("/var/lib/libvirt/qemu/nvram/web02_VARS.fd")
      nvram["template"].should eq("/usr/share/AAVMF/AAVMF_VARS.fd")
      doc.xpath_node("/domain/vcpu").not_nil!["current"]?.should be_nil
      doc.xpath_node("/domain/vcpu").not_nil!["placement"].should eq("static")
      doc.xpath_node("/domain/os").not_nil!["firmware"].should eq("efi")
      doc.xpath_node("/domain/os/loader").not_nil!.content.should eq("/usr/share/AAVMF/AAVMF_CODE.fd")
    end

    it "refuses disks that are not files" do
      xml = <<-XML
        <domain type='kvm'><name>x</name><devices>
        <disk type='block' device='disk'><source dev='/dev/vg/x'/><target dev='vda'/></disk>
        </devices></domain>
        XML
      interface = Hotdish::Backups::DomainXml::Interface.new("bridge", "br0")
      expect_raises(Hotdish::Backups::Error, /stored as files/) { Hotdish::Backups::DomainXml.rewrite(xml, options.call(interface)) }
    end

    it "refuses something that is not a domain" do
      interface = Hotdish::Backups::DomainXml::Interface.new("bridge", "br0")
      expect_raises(Hotdish::Backups::Error, /starts with network, not domain/) { Hotdish::Backups::DomainXml.rewrite("<network/>", options.call(interface)) }
    end
  end
end

describe Hotdish::Backups::BackupXml do
  it "describes a push mode full backup of the primary disk only" do
    xml = SpecSupport.fixture("backups/domain_live.xml")
    disks = Hotdish::Backups::DomainXml.disks(xml)
    primary = Hotdish::Backups::DomainXml.primary_disk(xml)
    result = Hotdish::Backups::BackupXml.build(disks, primary, "/var/lib/hotdish/host/scratch/web01-20261201T030405Z.qcow2")
    doc = XML.parse(result)
    doc.xpath_node("/domainbackup").not_nil!["mode"].should eq("push")
    doc.xpath_node("/domainbackup/incremental").should be_nil
    nodes = doc.xpath_nodes("/domainbackup/disks/disk")
    nodes.size.should eq(1)
    nodes.first["name"].should eq("vda")
    nodes.first["backup"].should eq("yes")
    nodes.first["type"].should eq("file")
    nodes.first.xpath_node("target").not_nil!["file"].should eq("/var/lib/hotdish/host/scratch/web01-20261201T030405Z.qcow2")
    nodes.first.xpath_node("driver").not_nil!["type"].should eq("qcow2")
  end

  it "excludes extra data disks explicitly" do
    disks = [
      Hotdish::Backups::DomainXml::Disk.new("disk", "vda", "/a.qcow2"),
      Hotdish::Backups::DomainXml::Disk.new("disk", "vdb", "/b.qcow2"),
      Hotdish::Backups::DomainXml::Disk.new("cdrom", "sda", "/c.iso"),
    ]
    doc = XML.parse(Hotdish::Backups::BackupXml.build(disks, disks.first, "/s/x.qcow2"))
    doc.xpath_nodes("/domainbackup/disks/disk").map { |node| {node["name"], node["backup"]} }.should eq([{"vda", "yes"}, {"vdb", "no"}])
  end

  it "escapes odd paths" do
    disk = Hotdish::Backups::DomainXml::Disk.new("disk", "vda", "/a")
    result = Hotdish::Backups::BackupXml.build([disk], disk, "/s/a&b<c>.qcow2")
    XML.parse(result).xpath_node("//target").not_nil!["file"].should eq("/s/a&b<c>.qcow2")
  end
end
