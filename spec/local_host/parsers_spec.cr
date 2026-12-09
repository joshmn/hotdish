require "../spec_helper"
require "../../src/hotdish/local_host/local_host"

private def fx(name : String) : String
  SpecSupport.fixture("local_host/#{name}")
end

describe Hotdish::LocalHost::Parsers do
  describe "DomainList" do
    it "reads names and skips blank lines" do
      Hotdish::LocalHost::Parsers::DomainList.parse(fx("list_all_name.txt")).should eq(["hdl-t3", "hdl-t4"])
    end

    it "handles empty output" do
      Hotdish::LocalHost::Parsers::DomainList.parse("\n\n").should be_empty
    end
  end

  describe "Dominfo" do
    it "parses a running domain" do
      info = Hotdish::LocalHost::Parsers::Dominfo.parse(fx("dominfo_running.txt"))
      info.name.should eq("hdl-t3")
      info.uuid.should eq("a0916f9c-947b-4d33-92ca-299ca7b9e78b")
      info.state.should eq(Hotdish::HostTypes::DomainState::Running)
      info.vcpus.should eq(2)
      info.max_memory_kb.should eq(2097152)
      info.memory_kb.should eq(2097152)
      info.autostart.should be_true
      info.persistent.should be_true
    end

    it "parses a shut off domain" do
      info = Hotdish::LocalHost::Parsers::Dominfo.parse(fx("dominfo_shutoff.txt"))
      info.state.should eq(Hotdish::HostTypes::DomainState::ShutOff)
      info.vcpus.should eq(1)
      info.max_memory_kb.should eq(1048576)
    end

    it "raises on garbage" do
      expect_raises(Hotdish::Host::Error) { Hotdish::LocalHost::Parsers::Dominfo.parse("nonsense") }
    end

    it "builds a DomainInfo with macs" do
      info = Hotdish::LocalHost::Parsers::Dominfo.parse(fx("dominfo_running.txt"))
      domain = Hotdish::LocalHost::Parsers::Dominfo.to_domain_info(info, ["52:54:00:aa:bb:03"])
      domain.macs.should eq(["52:54:00:aa:bb:03"])
      domain.name.should eq("hdl-t3")
    end
  end

  describe "Domiflist" do
    it "returns macs for running and shut off domains" do
      Hotdish::LocalHost::Parsers::Domiflist.macs(fx("domiflist_running.txt")).should eq(["52:54:00:aa:bb:03"])
      rows = Hotdish::LocalHost::Parsers::Domiflist.parse(fx("domiflist_shutoff.txt"))
      rows.size.should eq(1)
      rows.first.type.should eq("bridge")
      rows.first.source.should eq("br0")
      rows.first.model.should eq("virtio")
    end
  end

  describe "Domblklist" do
    it "finds the disk and cdrom targets" do
      rows = Hotdish::LocalHost::Parsers::Domblklist.parse(fx("domblklist_details.txt"))
      rows.size.should eq(2)
      Hotdish::LocalHost::Parsers::Domblklist.disk_target(rows, "/var/lib/hdlab/disks/hdl-t3.qcow2").should eq("vda")
      Hotdish::LocalHost::Parsers::Domblklist.cdrom_target(rows).should eq("sda")
    end

    it "keeps an empty cdrom source as nil" do
      rows = Hotdish::LocalHost::Parsers::Domblklist.parse("\n Type   Device   Target   Source\n---------------------------\n file   disk     vda      /a/b.qcow2\n file   cdrom    sda      -\n")
      rows.last.source.should be_nil
    end
  end

  describe "Vncdisplay" do
    it "maps the display to a port" do
      Hotdish::LocalHost::Parsers::Vncdisplay.parse(fx("vncdisplay.txt")).should eq(5900)
      Hotdish::LocalHost::Parsers::Vncdisplay.parse("127.0.0.1:3\n").should eq(5903)
      Hotdish::LocalHost::Parsers::Vncdisplay.parse(":1\n").should eq(5901)
    end

    it "returns nil when there is no display" do
      Hotdish::LocalHost::Parsers::Vncdisplay.parse("").should be_nil
      Hotdish::LocalHost::Parsers::Vncdisplay.parse("\n").should be_nil
    end
  end

  describe "Domifaddr" do
    it "groups continuation rows under their interface and drops prefixes" do
      interfaces = Hotdish::LocalHost::Parsers::Domifaddr.parse(fx("domifaddr_agent.txt"))
      interfaces.map(&.name).should contain("enp1s0")
      lo = interfaces.find! { |interface| interface.name == "lo" }
      lo.addresses.should contain("127.0.0.1")
      nic = interfaces.find! { |interface| interface.name == "enp1s0" }
      nic.mac.should eq("52:54:00:aa:bb:03")
      nic.addresses.first.should eq("192.168.122.57")
      nic.addresses.size.should be > 1
    end

    it "returns nothing for header-only output" do
      Hotdish::LocalHost::Parsers::Domifaddr.parse(" Name   MAC address   Protocol   Address\n------------------------\n\n").should be_empty
    end
  end

  describe "Domstats" do
    it "parses a running and a shut off domain" do
      samples = Hotdish::LocalHost::Parsers::Domstats.parse(fx("domstats_two.txt"))
      samples.map(&.name).should eq(["hdl-t3", "hdl-t4"])
      running = samples[0]
      running.domain_state.should eq(Hotdish::HostTypes::DomainState::Running)
      running.vcpus.should eq(2)
      running.cpu_time_ns.should eq(568954977000)
      running.memory_kb.should eq(2097152)
      running.memory_used_kb.should eq(2000388 - 1757280)
      running.disk_read_bytes.should eq(251944960 + 333824)
      running.disk_write_bytes.should eq(173587968)
      running.net_rx_bytes.should eq(12046)
      running.net_tx_bytes.should eq(2022)
      off = samples[1]
      off.domain_state.should eq(Hotdish::HostTypes::DomainState::ShutOff)
      off.disk_read_bytes.should eq(0)
      off.net_rx_bytes.should eq(0)
    end

    it "has no memory figure when the guest reports no balloon stats, since rss is the host's view" do
      text = "Domain: 'x'\n  state.state=1\n  balloon.current=1024\n  balloon.rss=512\n  vcpu.current=1\n"
      Hotdish::LocalHost::Parsers::Domstats.parse(text).first.memory_used_kb.should be_nil
    end

    it "has no memory figure with neither" do
      text = "Domain: 'x'\n  state.state=1\n  balloon.current=1024\n  vcpu.current=1\n"
      Hotdish::LocalHost::Parsers::Domstats.parse(text).first.memory_used_kb.should be_nil
    end
  end

  describe "DomainXml" do
    it "reads interfaces from a running network domain" do
      interfaces = Hotdish::LocalHost::Parsers::DomainXml.interfaces(fx("dumpxml_running.xml"))
      interfaces.size.should eq(1)
      interfaces.first.mac.should eq("52:54:00:aa:bb:03")
      interfaces.first.type.should eq("network")
      interfaces.first.source_attribute.should eq("network")
      interfaces.first.source_value.should eq("default")
      interfaces.first.model.should eq("virtio")
      interfaces.first.filter.should be_nil
    end

    it "replaces the filterref and keeps every other child of the interface" do
      xml = fx("dumpxml_bridge_shutoff.xml")
      device = Hotdish::LocalHost::Parsers::DomainXml.with_filter(xml, "52:54:00:AA:BB:04", "clean-traffic", ["10.77.0.44"]).not_nil!
      parsed = XML.parse(device)
      parsed.xpath_node("/interface").not_nil!["type"].should eq("bridge")
      parsed.xpath_node("/interface/mac").not_nil!["address"].should eq("52:54:00:aa:bb:04")
      parsed.xpath_node("/interface/source").not_nil!["bridge"].should eq("br0")
      parsed.xpath_node("/interface/model").not_nil!["type"].should eq("virtio")
      parsed.xpath_nodes("/interface/filterref").size.should eq(1)
      parsed.xpath_node("/interface/filterref").not_nil!["filter"].should eq("clean-traffic")
      parsed.xpath_node("/interface/filterref/parameter").not_nil!["name"].should eq("IP")
      parsed.xpath_node("/interface/filterref/parameter").not_nil!["value"].should eq("10.77.0.44")
    end

    it "keeps bandwidth, vlan, target and address children when filtering" do
      xml = "<domain><devices><interface type='bridge'><mac address='52:54:00:00:00:01'/><source bridge='br0'/><vlan><tag id='7'/></vlan><bandwidth><inbound average='1000'/></bandwidth><target dev='vnet3'/><model type='virtio'/><filterref filter='old'/><address type='pci' domain='0x0000' bus='0x01' slot='0x00' function='0x0'/></interface></devices></domain>"
      device = Hotdish::LocalHost::Parsers::DomainXml.with_filter(xml, "52:54:00:00:00:01", "clean-traffic", ["10.0.0.9"]).not_nil!
      parsed = XML.parse(device)
      parsed.xpath_node("/interface/vlan/tag").not_nil!["id"].should eq("7")
      parsed.xpath_node("/interface/bandwidth/inbound").not_nil!["average"].should eq("1000")
      parsed.xpath_node("/interface/target").not_nil!["dev"].should eq("vnet3")
      parsed.xpath_node("/interface/address").not_nil!["bus"].should eq("0x01")
      parsed.xpath_nodes("/interface/filterref").size.should eq(1)
      parsed.xpath_node("/interface/filterref").not_nil!["filter"].should eq("clean-traffic")
    end

    it "reads vcpu and memory counts from the inactive xml" do
      xml = "<domain><memory unit='MiB'>2</memory><currentMemory unit='KiB'>1024</currentMemory><vcpu current='1'>4</vcpu></domain>"
      Hotdish::LocalHost::Parsers::DomainXml.vcpus(xml).should eq(Hotdish::LocalHost::Parsers::DomainXml::Counts.new(4_i64, 1_i64))
      Hotdish::LocalHost::Parsers::DomainXml.memory_kb(xml).should eq(Hotdish::LocalHost::Parsers::DomainXml::Counts.new(2048_i64, 1024_i64))
    end

    it "reads existing filter parameters" do
      xml = <<-XML
        <domain><devices><interface type='bridge'><mac address='52:54:00:00:00:01'/><source bridge='br0'/><model type='virtio'/><filterref filter='clean-traffic'><parameter name='IP' value='10.0.0.5'/></filterref></interface></devices></domain>
        XML
      interface = Hotdish::LocalHost::Parsers::DomainXml.interfaces(xml).first
      interface.filter.should eq("clean-traffic")
      interface.filter_ips.should eq(["10.0.0.5"])
    end

    it "finds nothing for an unknown mac" do
      Hotdish::LocalHost::Parsers::DomainXml.find_interface(fx("dumpxml_bridge_shutoff.xml"), "52:54:00:ff:ff:ff").should be_nil
    end

    it "reads the vnc port" do
      Hotdish::LocalHost::Parsers::DomainXml.vnc_port(fx("dumpxml_running.xml")).should eq(5900)
    end
  end

  describe "QemuAgent" do
    it "builds commands" do
      Hotdish::LocalHost::Parsers::QemuAgent.command("guest-ping").should eq(%({"execute":"guest-ping"}))
      JSON.parse(Hotdish::LocalHost::Parsers::QemuAgent.command("guest-exec-status") { |json| json.field "pid", 12 }).should eq(JSON.parse(%({"execute":"guest-exec-status","arguments":{"pid":12}})))
    end

    it "returns the payload of a good reply" do
      Hotdish::LocalHost::Parsers::QemuAgent.pid(fx("agent_exec_pid.json")).should eq(1519)
    end

    it "raises on an error reply" do
      expect_raises(Hotdish::LocalHost::Parsers::QemuAgent::Error, /has not been found/) do
        Hotdish::LocalHost::Parsers::QemuAgent.reply(%({"error":{"class":"CommandNotFound","desc":"the command nope has not been found"}}))
      end
    end

    it "raises on non json" do
      expect_raises(Hotdish::LocalHost::Parsers::QemuAgent::Error) { Hotdish::LocalHost::Parsers::QemuAgent.reply("error: nope") }
    end

    it "decodes an exited status" do
      status = Hotdish::LocalHost::Parsers::QemuAgent.exec_status(fx("agent_exec_status_done.json"))
      status.exited.should be_true
      status.exit_code.should eq(0)
      String.new(status.stdout).should contain("Linux")
    end

    it "reports a running status as not exited" do
      Hotdish::LocalHost::Parsers::QemuAgent.exec_status(%({"return":{"exited":false}})).exited.should be_false
    end

    it "maps a signal to 128 plus the signal" do
      status = Hotdish::LocalHost::Parsers::QemuAgent.exec_status(%({"return":{"exited":true,"signal":9}}))
      status.exit_code.should eq(137)
    end

    it "reads file handles" do
      Hotdish::LocalHost::Parsers::QemuAgent.handle(%({"return":1000})).should eq(1000)
    end
  end

  describe "ProcFs" do
    it "reads cpu times" do
      times = Hotdish::LocalHost::Parsers::ProcFs.cpu_times(fx("proc_stat.txt"))
      times.total.should eq(71484 + 3336 + 35599 + 60932054 + 8545 + 0 + 2711 + 0)
      times.idle.should eq(60932054 + 8545)
    end

    it "reads memory" do
      memory = Hotdish::LocalHost::Parsers::ProcFs.memory(fx("proc_meminfo.txt"))
      memory.total_kb.should eq(16414656)
      memory.available_kb.should eq(14430220)
    end

    it "estimates available memory on old kernels" do
      memory = Hotdish::LocalHost::Parsers::ProcFs.memory("MemTotal: 1000 kB\nMemFree: 100 kB\nBuffers: 50 kB\nCached: 200 kB\n")
      memory.available_kb.should eq(350)
    end

    it "reads load and uptime" do
      load = Hotdish::LocalHost::Parsers::ProcFs.load("0.52 0.31 0.15 1/622 9371\n")
      {load.load1, load.load5, load.load15}.should eq({0.52, 0.31, 0.15})
      Hotdish::LocalHost::Parsers::ProcFs.uptime(fx("proc_uptime.txt")).should eq(38168)
    end
  end

  describe "Diskstats" do
    it "keeps whole disks and drops partitions, loops and zram" do
      counters = Hotdish::LocalHost::Parsers::Diskstats.parse(fx("proc_diskstats.txt"))
      counters.keys.sort.should eq(["vda", "vdb", "vdc"])
      counters["vdb"].read_bytes.should eq(201373000_i64 * 512)
      counters["vdb"].write_bytes.should eq(37877344_i64 * 512)
    end

    it "tells partitions from disks" do
      %w[sda sdb vda nvme0n1 mmcblk0 xvda].each { |name| Hotdish::LocalHost::Parsers::Diskstats.whole_disk?(name).should be_true }
      %w[sda1 vdb2 nvme0n1p3 mmcblk0p1 loop0 dm-0 md0 zram0 nbd1 sr0].each { |name| Hotdish::LocalHost::Parsers::Diskstats.whole_disk?(name).should be_false }
    end

    it "sums totals" do
      totals = Hotdish::LocalHost::Parsers::Diskstats.totals(Hotdish::LocalHost::Parsers::Diskstats.parse(fx("proc_diskstats.txt")))
      totals.read_bytes.should eq((31640392_i64 + 201373000 + 4464) * 512)
    end
  end

  describe "NetDev" do
    it "skips loopback, vnet, tap and friends" do
      counters = Hotdish::LocalHost::Parsers::NetDev.parse(fx("proc_net_dev.txt"))
      counters.keys.should eq(["tunl0", "sit0", "ip6tnl0", "eth0", "br0"])
      counters["eth0"].rx_bytes.should eq(235420703)
      counters["eth0"].tx_bytes.should eq(463454)
    end

    it "filters guest taps" do
      text = "  eth0: 10 1 0 0 0 0 0 0 20 1 0 0 0 0 0 0\nvnet3: 5 1 0 0 0 0 0 0 5 1 0 0 0 0 0 0\n  tap0: 5 1 0 0 0 0 0 0 5 1 0 0 0 0 0 0\nveth1a: 5 1 0 0 0 0 0 0 5 1 0 0 0 0 0 0\n"
      Hotdish::LocalHost::Parsers::NetDev.parse(text).keys.should eq(["eth0"])
    end
  end

  describe "Df" do
    it "keeps real mounts and dedupes by device" do
      usages = Hotdish::LocalHost::Parsers::Df.parse(fx("df.txt"))
      usages.map(&.mount).should eq(["/"])
      usages.first.device.should eq("/dev/vdb1")
      usages.first.total_bytes.should eq(1262187782144)
      usages.first.used_bytes.should eq(118845722624)
      usages.first.percent.should eq(9.4)
    end

    it "keeps mount points with spaces" do
      usages = Hotdish::LocalHost::Parsers::Df.parse("/dev/sdb1 ext4 1000 500 /mnt/my disk\n")
      usages.first.mount.should eq("/mnt/my disk")
    end

    it "reads size and available for a path" do
      Hotdish::LocalHost::Parsers::Df.sizes("1B-blocks         Avail\n1262187782144 1143342059520\n").should eq({1262187782144, 1143342059520})
      Hotdish::LocalHost::Parsers::Df.sizes("").should be_nil
    end
  end

  describe "Mdstat" do
    it "reads healthy, degraded and rebuilding arrays" do
      arrays = Hotdish::LocalHost::Parsers::Mdstat.parse(fx("proc_mdstat.txt"))
      arrays.map(&.name).should eq(["md1", "md0", "md2"])
      arrays[0].degraded.should be_false
      arrays[0].state.should eq("active")
      arrays[1].degraded.should be_true
      arrays[2].degraded.should be_true
      arrays[2].state.should eq("recovering")
    end

    it "returns nothing with no arrays" do
      Hotdish::LocalHost::Parsers::Mdstat.parse("Personalities :\nunused devices: <none>\n").should be_empty
    end
  end

  describe "Hwmon" do
    it "reads labelled and unlabelled sensors" do
      root = SpecSupport.tmpdir
      Dir.mkdir_p(File.join(root, "hwmon0"))
      File.write(File.join(root, "hwmon0", "name"), "coretemp\n")
      File.write(File.join(root, "hwmon0", "temp1_input"), "45000\n")
      File.write(File.join(root, "hwmon0", "temp1_label"), "Package id 0\n")
      File.write(File.join(root, "hwmon0", "temp2_input"), "43500\n")
      Dir.mkdir_p(File.join(root, "hwmon1"))
      File.write(File.join(root, "hwmon1", "temp1_input"), "junk\n")
      readings = Hotdish::LocalHost::Parsers::Hwmon.read(root)
      readings.map(&.label).should eq(["coretemp Package id 0", "coretemp temp2"])
      readings.map(&.celsius).should eq([45.0, 43.5])
    end

    it "numbers chips that show up more than once, like the CPUs of a two socket server" do
      root = SpecSupport.tmpdir
      [{"hwmon0", "coretemp", "Package id 0", "50000"}, {"hwmon1", "nvme", "Composite", "41000"}, {"hwmon2", "coretemp", "Package id 1", "47000"}].each do |(directory, chip, label, value)|
        Dir.mkdir_p(File.join(root, directory))
        File.write(File.join(root, directory, "name"), "#{chip}\n")
        File.write(File.join(root, directory, "temp1_input"), "#{value}\n")
        File.write(File.join(root, directory, "temp1_label"), "#{label}\n")
      end
      readings = Hotdish::LocalHost::Parsers::Hwmon.read(root)
      readings.map(&.label).should eq(["coretemp 1 Package id 0", "nvme Composite", "coretemp 2 Package id 1"])
      readings.map(&.chip).should eq(["coretemp 1", "nvme", "coretemp 2"])
    end

    it "returns nothing when the directory is missing" do
      Hotdish::LocalHost::Parsers::Hwmon.read("/nonexistent/hwmon").should be_empty
    end
  end

  describe "Helper" do
    it "parses pending updates" do
      updates = Hotdish::LocalHost::Parsers::Helper.pending_updates(fx("pending_updates.json"))
      updates.count.should eq(14)
      updates.security_count.should eq(3)
      updates.reboot_required.should be_true
      updates.packages.should eq(["libc6", "openssl", "linux-image-generic"])
    end

    it "parses smart reports" do
      reports = Hotdish::LocalHost::Parsers::Helper.smart(fx("smart.json"))
      reports.map(&.device).should eq(["/dev/sda", "/dev/nvme0"])
      reports.map(&.healthy).should eq([true, false])
    end

    it "parses hardening checks" do
      checks = Hotdish::LocalHost::Parsers::Helper.hardening(fx("hardening_check.json"))
      checks.map(&.key).should eq(["ssh_key_only", "firewall", "apparmor"])
      checks.last.ok.should be_false
    end

    it "wraps malformed output" do
      expect_raises(Hotdish::Host::Error) { Hotdish::LocalHost::Parsers::Helper.smart("not json") }
      expect_raises(Hotdish::Host::Error) { Hotdish::LocalHost::Parsers::Helper.pending_updates(%({"count": "x"})) }
    end
  end

  describe "QemuImg" do
    it "reads the top level virtual size, not the nested file child" do
      Hotdish::LocalHost::Parsers::QemuImg.virtual_size(fx("qemu_img_info.json")).should eq(8589934592)
    end

    it "wraps bad output" do
      expect_raises(Hotdish::Host::Error) { Hotdish::LocalHost::Parsers::QemuImg.virtual_size("qemu-img: nope") }
    end
  end

  describe "Checksums" do
    it "finds the digest for a file and ignores the binary marker" do
      Hotdish::LocalHost::Parsers::Checksums.find(fx("ubuntu_sha256sums.txt"), "ubuntu-24.04-server-cloudimg-arm64.img").should eq("50e24e1fb79e89116e939d90aa7738f7af48c442fa1bc2510131e0b39c50348e")
    end

    it "does not match a prefix" do
      Hotdish::LocalHost::Parsers::Checksums.find(fx("ubuntu_sha256sums.txt"), "ubuntu-24.04-server-cloudimg-arm64").should be_nil
    end
  end
end

describe Hotdish::LocalHost::Parsers::DiskXml do
  it "reads a disk's chain from the live domain, top first" do
    xml = <<-XML
      <domain>
        <devices>
          <disk type='file' device='disk'>
            <source file='/d/web01.qcow2.hd-2' index='3'/>
            <backingStore type='file' index='2'>
              <format type='qcow2'/>
              <source file='/d/web01.qcow2.hd-1'/>
              <backingStore type='file' index='1'>
                <format type='qcow2'/>
                <source file='/d/web01.qcow2'/>
                <backingStore/>
              </backingStore>
            </backingStore>
            <target dev='vda' bus='virtio'/>
          </disk>
          <disk type='file' device='cdrom'>
            <source file='/d/seed.iso'/>
            <target dev='sda' bus='sata'/>
          </disk>
        </devices>
      </domain>
      XML
    Hotdish::LocalHost::Parsers::DiskXml.chain(xml, "vda").should eq(["/d/web01.qcow2.hd-2", "/d/web01.qcow2.hd-1", "/d/web01.qcow2"])
    Hotdish::LocalHost::Parsers::DiskXml.chain(xml, "vdb").should be_empty
  end
end

describe Hotdish::LocalHost::Parsers::BlockJob do
  it "reads whole and decimal percentages" do
    Hotdish::LocalHost::Parsers::BlockJob.percent("Active Block Commit: [ 57 %]").should eq(57)
    Hotdish::LocalHost::Parsers::BlockJob.percent("Active Block Commit: [100 %]").should eq(100)
    Hotdish::LocalHost::Parsers::BlockJob.percent("Active Block Commit: [100.00 %]").should eq(100)
    Hotdish::LocalHost::Parsers::BlockJob.percent("Block Commit: [ 42.50 %]").should eq(42)
    Hotdish::LocalHost::Parsers::BlockJob.percent("No current block job for vda").should be_nil
  end

  it "reads the bytes copied from the raw output" do
    raw = " type=Block Copy\n bandwidth=0\n cur=5368709120\n end=21474836480\n"
    Hotdish::LocalHost::Parsers::BlockJob.bytes(raw).should eq({5368709120_i64, 21474836480_i64})
    Hotdish::LocalHost::Parsers::BlockJob.bytes("Block Copy: [ 25 %]").should be_nil
    Hotdish::LocalHost::Parsers::BlockJob.bytes("No current block job for vda").should be_nil
  end
end

describe Hotdish::LocalHost::Parsers::GuestFs do
  it "keeps real filesystems once each and drops snaps and bind mounts" do
    reply = Hotdish::LocalHost::Parsers::QemuAgent.reply(SpecSupport.fixture("local_host/guest_fsinfo.json"))
    filesystems = Hotdish::LocalHost::Parsers::GuestFs.parse(reply).not_nil!
    filesystems.map(&.mount).should eq(["/", "/boot/efi", "/srv/data"])
    root = filesystems.first
    root.type.should eq("ext4")
    root.used_bytes.should eq(15246819328_i64)
    root.percent.should eq(73.9)
  end

  it "says nothing about sizes when the agent is too old to report them" do
    reply = JSON.parse(%([{"name":"vda1","mountpoint":"/","type":"ext4","disk":[]}]))
    Hotdish::LocalHost::Parsers::GuestFs.parse(reply).should be_nil
  end

  it "returns an empty list when only skipped filesystems have sizes" do
    reply = JSON.parse(%([{"name":"loop0","mountpoint":"/snap/lxd/1","type":"squashfs","used-bytes":5,"total-bytes":5}]))
    Hotdish::LocalHost::Parsers::GuestFs.parse(reply).should eq([] of Hotdish::HostTypes::GuestFilesystem)
  end
end

describe Hotdish::LocalHost::Parsers::Du do
  it "reads bytes per path" do
    text = "9663676416\t/var/lib/hotdish/host/disks/web-01.qcow2\n1048576\t/var/lib/hotdish/host/disks/web-01_data.qcow2\nnot a line\n"
    Hotdish::LocalHost::Parsers::Du.parse(text).should eq({
      "/var/lib/hotdish/host/disks/web-01.qcow2"      => 9663676416_i64,
      "/var/lib/hotdish/host/disks/web-01_data.qcow2" => 1048576_i64,
    })
  end
end

describe Hotdish::LocalHost::Parsers::HostFacts do
  it "reads the cpu model, the os name and the newest kernel" do
    facts = Hotdish::LocalHost::Parsers::HostFacts
    facts.cpu_model("processor\t: 0\nvendor_id\t: AuthenticAMD\nmodel name\t: AMD EPYC 7443P 24-Core Processor\n").should eq("AMD EPYC 7443P 24-Core Processor")
    facts.cpu_model("processor\t: 0\n").should be_nil
    facts.os_name(%(NAME="Ubuntu"\nPRETTY_NAME="Ubuntu 24.04.1 LTS"\nID=ubuntu\n)).should eq("Ubuntu 24.04.1 LTS")
    facts.os_name("ID=alpine\n").should be_nil
    facts.newest_kernel(["6.8.0-45-generic", "6.8.0-49-generic", "6.8.0-9-generic", "extra"]).should eq("6.8.0-49-generic")
    facts.newest_kernel([] of String).should be_nil
  end
end
