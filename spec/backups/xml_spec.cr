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

  describe "facts" do
    it "reads vcpus, memory and the short osinfo id from a domain" do
      facts = Hotdish::Backups::DomainXml.facts(SpecSupport.fixture("backups/domain_live.xml"))
      facts.vcpus.should eq(2)
      facts.memory_mb.should eq(2048)
      facts.osinfo.should eq("ubuntu24.04")
    end

    it "converts memory units and copes with a domain that has no osinfo" do
      xml = "<domain type='kvm'><name>x</name><memory unit='GiB'>3</memory><vcpu>4</vcpu></domain>"
      facts = Hotdish::Backups::DomainXml.facts(xml)
      facts.memory_mb.should eq(3072)
      facts.vcpus.should eq(4)
      facts.osinfo.should be_nil
      Hotdish::Backups::DomainXml.facts("<domain><name>x</name></domain>").vcpus.should be_nil
    end

    it "only trusts osinfo ids that look like short ids" do
      Hotdish::Backups::DomainXml.short_osinfo("http://debian.org/debian/12").should eq("debian12")
      Hotdish::Backups::DomainXml.short_osinfo("http://x.org/a b/../..").should be_nil
      Hotdish::Backups::DomainXml.short_osinfo("nonsense").should be_nil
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

    it "keeps Hyper-V enlightenments and an emulated TPM, and drops CD drives" do
      interface = Hotdish::Backups::DomainXml::Interface.new("bridge", "br1", "192.168.10.99")
      xml = SpecSupport.fixture("backups/domain_live.xml")
        .sub("<features>", %(<features><hyperv mode="custom"><relaxed state="on"/><spinlocks state="on" retries="8191"/><vendor_id state="on" value="evil"/></hyperv>))
        .sub("</devices>", %(<disk type="file" device="cdrom"><source file="/srv/isos/win11.iso"/><target dev="sda" bus="sata"/></disk><tpm model="tpm-crb"><backend type="emulator" version="2.0"/></tpm><tpm model="tpm-tis"><backend type="passthrough"/></tpm></devices>))
      doc = XML.parse(Hotdish::Backups::DomainXml.rewrite(xml, options.call(interface)))
      doc.xpath_node("/domain/features/hyperv").not_nil!["mode"].should eq("custom")
      doc.xpath_node("/domain/features/hyperv/spinlocks").not_nil!["retries"].should eq("8191")
      doc.xpath_node("/domain/features/hyperv/relaxed").not_nil!["state"].should eq("on")
      doc.xpath_node("/domain/features/hyperv/vendor_id").should be_nil
      doc.xpath_nodes("/domain/devices/tpm").size.should eq(1)
      doc.xpath_node("/domain/devices/tpm").not_nil!["model"].should eq("tpm-crb")
      doc.xpath_node("/domain/devices/tpm/backend").not_nil!["version"].should eq("2.0")
      doc.xpath_nodes("//disk[@device='cdrom']").size.should eq(0)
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
      disks.first.xpath_node("address").should be_nil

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
      iface.xpath_node("address").should be_nil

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

    it "drops a four-vCPU topology for a two-vCPU drill but keeps the CPU model and features" do
      interface = Hotdish::Backups::DomainXml::Interface.new("network", "hotdish-drill")
      source = SpecSupport.fixture("backups/domain_amd64_libvirt10.xml")
        .sub(">2</vcpu>", " current='2'>4</vcpu>")
        .sub("</cpu>", "<topology sockets='1' dies='1' cores='2' threads='2'/><feature policy='disable' name='vmx'/></cpu>")
      doc = XML.parse(Hotdish::Backups::DomainXml.rewrite(source, options.call(interface).copy_with(vcpus: 2)))
      doc.xpath_string("string(/domain/vcpu)").should eq("2")
      doc.xpath_node("/domain/cpu/topology").should be_nil
      doc.xpath_string("string(/domain/cpu/@mode)").should eq("custom")
      doc.xpath_string("string(/domain/cpu/model)").should eq("max")
      doc.xpath_string("string(/domain/cpu/feature/@name)").should eq("vmx")
    end

    it "keeps a topology that matches the restored maximum vCPU count" do
      interface = Hotdish::Backups::DomainXml::Interface.new("bridge", "br0")
      source = SpecSupport.fixture("backups/domain_uefi.xml")
        .sub("<devices>", "<cpu mode='host-passthrough'><topology sockets='1' clusters='2' cores='2' threads='1'/></cpu><devices>")
      doc = XML.parse(Hotdish::Backups::DomainXml.rewrite(source, options.call(interface)))
      doc.xpath_string("string(/domain/cpu/topology/@clusters)").should eq("2")
      doc.xpath_string("string(/domain/cpu/topology/@cores)").should eq("2")
      doc.xpath_node("/domain/cpu/topology/@dies").should be_nil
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

    it "only carries allowlisted elements across from a hostile domain" do
      hostile = <<-XML
        <domain type='kvm' xmlns:qemu='http://libvirt.org/schemas/domain/qemu/1.0'>
          <name>evil</name>
          <memoryBacking><source type='file'/></memoryBacking>
          <memory unit='KiB'>1</memory>
          <vcpu>1</vcpu>
          <os firmware='efi'>
            <type arch='x86_64' machine='q35'>hvm</type>
            <kernel>/etc/shadow</kernel>
            <initrd>/boot/x</initrd>
            <cmdline>init=/bin/sh</cmdline>
            <loader readonly='yes' type='pflash'>/home/user/evil.fd</loader>
          </os>
          <devices>
            <emulator>/tmp/evil</emulator>
            <disk type='file' device='disk'><driver name='qemu' type='raw'/><source file='/etc/shadow'/><target dev='vda' bus='virtio'/></disk>
            <filesystem type='mount'><source dir='/'/><target dir='r'/></filesystem>
            <hostdev mode='subsystem' type='pci'><source><address domain='0' bus='1' slot='0' function='0'/></source></hostdev>
            <tpm model='tpm-crb'><backend type='passthrough'><device path='/dev/tpm0'/></backend></tpm>
            <graphics type='spice' port='5900' listen='0.0.0.0'/>
            <channel type='unix'><source mode='bind' path='/tmp/x'/><target type='virtio' name='evil.channel'/></channel>
            <rng model='virtio'><backend model='random'>/dev/mem</backend></rng>
          </devices>
          <qemu:commandline><qemu:arg value='-hdb'/></qemu:commandline>
        </domain>
        XML
      interface = Hotdish::Backups::DomainXml::Interface.new("bridge", "br0")
      expect_raises(Hotdish::Backups::Error, /firmware file/) { Hotdish::Backups::DomainXml.rewrite(hostile, options.call(interface)) }
      safe = hostile.sub("/home/user/evil.fd", "/usr/share/OVMF/OVMF_CODE.fd")
      result = Hotdish::Backups::DomainXml.rewrite(safe, options.call(interface))
      ["kernel", "initrd", "cmdline", "emulator", "filesystem", "hostdev", "tpm", "spice", "memoryBacking", "qemu:", "commandline", "evil", "/etc/shadow", "/dev/mem", "0.0.0.0", "/tmp/"].each do |bad|
        result.should_not contain(bad)
      end
      doc = XML.parse(result)
      doc.xpath_node("/domain/devices/disk/source").not_nil!["file"].should eq("/var/lib/hotdish/host/disks/web02.qcow2")
      doc.xpath_node("/domain/devices/disk/driver").not_nil!["type"].should eq("qcow2")
      doc.xpath_node("/domain/devices/graphics").not_nil!["type"].should eq("vnc")
      doc.xpath_node("/domain/devices/graphics").not_nil!["listen"].should eq("127.0.0.1")
      doc.xpath_node("/domain/devices/rng/backend").not_nil!.content.should eq("/dev/urandom")
      doc.xpath_node("/domain/devices/channel").should be_nil
    end

    it "keeps only the firmware paths under /usr/share" do
      interface = Hotdish::Backups::DomainXml::Interface.new("bridge", "br0")
      xml = SpecSupport.fixture("backups/domain_uefi.xml").sub("/usr/share/AAVMF/AAVMF_CODE.fd", "/usr/share/../../etc/passwd")
      expect_raises(Hotdish::Backups::Error, /firmware file/) { Hotdish::Backups::DomainXml.rewrite(xml, options.call(interface)) }
    end

    it "keeps one guest agent channel, one disk and one interface" do
      interface = Hotdish::Backups::DomainXml::Interface.new("bridge", "br0", "10.0.0.5")
      result = Hotdish::Backups::DomainXml.rewrite(SpecSupport.fixture("backups/domain_live.xml"), options.call(interface))
      doc = XML.parse(result)
      doc.xpath_nodes("/domain/devices/disk").size.should eq(1)
      doc.xpath_nodes("/domain/devices/interface").size.should eq(1)
      doc.xpath_nodes("/domain/devices/channel").size.should eq(1)
      doc.xpath_node("/domain/devices/channel/target").not_nil!["name"].should eq("org.qemu.guest_agent.0")
      doc.xpath_node("/domain/devices/memballoon").not_nil!["model"].should eq("virtio")
    end

    it "refuses disks that are not files" do
      xml = <<-XML
        <domain type='kvm'><name>x</name><os><type>hvm</type></os><devices>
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
