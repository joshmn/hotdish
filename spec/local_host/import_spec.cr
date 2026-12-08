require "../spec_helper"
require "xml"
require "./support/harness"

private def foreign_xml : String
  SpecSupport.fixture("local_host/dumpxml_foreign.xml")
end

private def import_disks : Array(Hotdish::HostTypes::ImportDiskSpec)
  [
    Hotdish::HostTypes::ImportDiskSpec.new("vda", "/var/lib/hotdish/host/disks/web-01.qcow2", 80_i64 * 1024 * 1024 * 1024),
    Hotdish::HostTypes::ImportDiskSpec.new("vdb", "/var/lib/hotdish/host/disks/web-01_data.qcow2", 200_i64 * 1024 * 1024 * 1024),
  ]
end

private def converted : XML::Node
  XML.parse(Hotdish::LocalHost::ImportXml.convert(foreign_xml, import_disks, "/var/lib/hotdish/host/console/web-01.log", true))
end

private def raw_job(done : Int64, total : Int64) : String
  " type=Block Copy\n bandwidth=0\n cur=#{done}\n end=#{total}\n"
end

private def import_harness(blockcopy_fails : Bool = false, pivot_busy : Int32 = 0, vanishes : Bool = false) : SpecSupport::Harness
  harness = SpecSupport::Harness.new("running")
  harness.host.import_poll_interval = 0.seconds
  total = 10_i64 * 1024 * 1024 * 1024
  polls = Hash(String, Int32).new(0)
  busy = pivot_busy
  harness.runner.handle do |command, args, _|
    next unless command == "virsh"
    case args[2]?
    when "dominfo"
      SpecSupport::ScriptedRunner.result(SpecSupport.fixture("local_host/dominfo_running.txt").gsub("hdl-t3", "web-01"))
    when "dumpxml"
      SpecSupport::ScriptedRunner.result(foreign_xml)
    when "blockcopy"
      blockcopy_fails && args[4]? == "vdb" ? SpecSupport::ScriptedRunner.result("", "error: no space left on device", 1) : SpecSupport::ScriptedRunner.result
    when "blockjob"
      target = args[4]? || ""
      if args.includes?("--raw")
        next SpecSupport::ScriptedRunner.result("No current block job for #{target}\n") if vanishes && polls[target] >= 1
        step = polls[target]
        polls[target] += 1
        SpecSupport::ScriptedRunner.result(raw_job({total * step // 4, total}.min, total))
      elsif args.includes?("--pivot") && busy > 0
        busy -= 1
        SpecSupport::ScriptedRunner.result("", "error: block copy still active: disk '#{target}' not ready for pivot yet", 1)
      else
        SpecSupport::ScriptedRunner.result
      end
    end
  end
  harness.runner.handle do |command, args, _|
    next unless command == "qemu-img" && args[0] == "create"
    File.write(args[3], "disk")
    SpecSupport::ScriptedRunner.result
  end
  harness
end

private def spec_for(harness : SpecSupport::Harness) : Hotdish::HostTypes::ImportSpec
  disks = [
    Hotdish::HostTypes::ImportDiskSpec.new("vda", Hotdish::Paths.disk("web-01"), 1024_i64),
    Hotdish::HostTypes::ImportDiskSpec.new("vdb", Hotdish::Paths.data_disk("web-01", "data"), 2048_i64),
  ]
  Hotdish::HostTypes::ImportSpec.new("web-01", "a0916f9c-947b-4d33-92ca-299ca7b9e78b", disks, false)
end

private def defined(harness : SpecSupport::Harness) : Array(String)
  harness.runner.calls.select { |call| call.args.includes?("define") }.compact_map(&.input)
end

describe Hotdish::LocalHost::ImportXml do
  it "points every disk at its copy in hot dish's folder" do
    document = converted
    vda = document.xpath_node("/domain/devices/disk[target/@dev='vda']").not_nil!
    vda.xpath_node("source").not_nil!["file"].should eq("/var/lib/hotdish/host/disks/web-01.qcow2")
    vdb = document.xpath_node("/domain/devices/disk[target/@dev='vdb']").not_nil!
    vdb["type"].should eq("file")
    vdb.xpath_node("source").not_nil!["file"].should eq("/var/lib/hotdish/host/disks/web-01_data.qcow2")
    vdb.xpath_node("source").not_nil!["dev"]?.should be_nil
    vdb.xpath_node("driver").not_nil!["type"].should eq("qcow2")
    vdb.xpath_node("driver").not_nil!["discard"].should eq("unmap")
    vdb.xpath_node("serial").not_nil!.content.should eq("data")
  end

  it "keeps the disk bus, the machine type and the cd" do
    document = converted
    document.xpath_node("/domain/devices/disk[target/@dev='vda']/target").not_nil!["bus"].should eq("virtio")
    document.xpath_node("/domain/os/type").not_nil!["machine"].should eq("pc-q35-6.2")
    document.xpath_node("/domain/devices/disk[@device='cdrom']/source").not_nil!["file"].should eq("/var/lib/libvirt/images/web-01-seed.iso")
  end

  it "turns spice into vnc that only listens locally" do
    document = converted
    graphics = document.xpath_nodes("/domain/devices/graphics")
    graphics.size.should eq(1)
    graphics.first["type"].should eq("vnc")
    graphics.first["listen"].should eq("127.0.0.1")
    graphics.first.children.select(&.element?).should be_empty
    document.xpath_node("/domain/devices/channel[@type='spicevmc']").should be_nil
    document.xpath_node("/domain/devices/redirdev").should be_nil
  end

  it "adds what hot dish needs once" do
    document = converted
    document.xpath_nodes("/domain/devices/serial").size.should eq(1)
    document.xpath_node("/domain/devices/serial/log").not_nil!["file"].should eq("/var/lib/hotdish/host/console/web-01.log")
    document.xpath_nodes("/domain/devices/console").size.should eq(1)
    document.xpath_nodes("/domain/devices/channel/target[@name='org.qemu.guest_agent.0']").size.should eq(1)
    document.xpath_node("/domain/devices/memballoon/stats").not_nil!["period"].should eq("5")
    document.xpath_node("/domain/devices/memballoon").not_nil!["freePageReporting"].should eq("on")
    document.xpath_node("/domain/devices/watchdog").not_nil!["model"].should eq("i6300esb")
    document.xpath_node("/domain/on_crash").not_nil!.content.should eq("restart")
    document.xpath_nodes("/domain/devices/rng").size.should eq(1)
    document.xpath_nodes("/domain/devices/panic").size.should eq(1)
    document.xpath_node("/domain/uuid").not_nil!.content.should eq("a0916f9c-947b-4d33-92ca-299ca7b9e78b")
  end

  it "only repoints the disks when putting a vm back" do
    document = XML.parse(Hotdish::LocalHost::ImportXml.repoint(foreign_xml, import_disks[0, 1]))
    document.xpath_node("/domain/devices/disk[target/@dev='vda']/source").not_nil!["file"].should eq("/var/lib/hotdish/host/disks/web-01.qcow2")
    document.xpath_node("/domain/devices/disk[target/@dev='vdb']/source").not_nil!["dev"].should eq("/dev/vg0/web-01-data")
    document.xpath_node("/domain/devices/graphics").not_nil!["type"].should eq("spice")
  end
end

describe Hotdish::LocalHost::ImportText do
  it "reads the guest's addresses, gateway and login users" do
    text = <<-TEXT
      2: enp1s0    inet 203.0.113.24/24 brd 203.0.113.255 scope global enp1s0\\       valid_lft forever preferred_lft forever
      2: enp1s0    inet6 2001:db8::24/64 scope global \\       valid_lft forever preferred_lft forever
      --hotdish--
      default via 203.0.113.1 dev enp1s0 proto static
      --hotdish--
      root:x:0:0:root:/root:/bin/bash
      deploy:x:1000:1000:,,,:/home/deploy:/bin/bash
      backup:x:1001:1001::/home/backup:/usr/sbin/nologin
      nobody:x:65534:65534:nobody:/nonexistent:/usr/sbin/nologin
      TEXT
    addresses, route, users = Hotdish::LocalHost::ImportText.sections(text)
    Hotdish::LocalHost::ImportText.addresses(addresses).map(&.address).should eq(["203.0.113.24/24", "2001:db8::24/64"])
    Hotdish::LocalHost::ImportText.addresses(addresses).first.interface.should eq("enp1s0")
    Hotdish::LocalHost::ImportText.gateway(route).should eq("203.0.113.1")
    Hotdish::LocalHost::ImportText.users(users).should eq(["deploy"])
  end

  it "notes cron lines that drive virsh" do
    text = "# m h dom mon dow\nSHELL=/bin/sh\n*/5 * * * * root /usr/local/bin/vmctl.sh sync\n0 3 * * * root virsh snapshot-create-as web-01\n"
    Hotdish::LocalHost::ImportText.notes("/etc/cron.d/vmctl", text).should eq(["/etc/cron.d/vmctl runs: 0 3 * * * root virsh snapshot-create-as web-01"])
  end
end

describe "Hotdish::LocalHost#import_domain" do
  it "copies the disks live and saves the hot dish setup without restarting" do
    harness = import_harness
    fallback = XML.parse(harness.host.import_domain(spec_for(harness), harness.reporter))
    fallback.xpath_node("/domain/devices/disk[target/@dev='vdb']/source").not_nil!["file"].should eq(Hotdish::Paths.data_disk("web-01", "data"))
    fallback.xpath_node("/domain/devices/graphics").not_nil!["type"].should eq("spice")
    copies = harness.runner.calls.select { |call| call.args.includes?("blockcopy") }
    copies.size.should eq(2)
    copies.first.args.should contain("--transient-job")
    copies.first.args.should_not contain("--wait")
    pivots = harness.runner.calls.select { |call| call.args.includes?("blockjob") && call.args.includes?("--pivot") }
    pivots.map(&.args[4]).should eq(["vda", "vdb"])
    XML.parse(defined(harness).first).xpath_node("/domain/devices/graphics").not_nil!["type"].should eq("vnc")
    harness.runner.ran?("virsh", "-c", "qemu:///system", "shutdown").should be_false
    harness.runner.ran?("virsh", "-c", "qemu:///system", "destroy").should be_false
    harness.runner.ran?("virsh", "-c", "qemu:///system", "autostart", "web-01").should be_true
  end

  it "reports how far each copy is while it runs, instead of going quiet" do
    harness = import_harness
    harness.host.import_domain(spec_for(harness), harness.reporter)
    copying = harness.reporter.updates.select { |update| update.phase == "copying vda while web-01 keeps running" && update.bytes_total }
    copying.map(&.percent).should eq([0.0, 25.0, 50.0, 75.0, 100.0])
    copying.last.bytes_done.should eq(10_i64 * 1024 * 1024 * 1024)
    lines = harness.reporter.lines
    lines.should contain("vda: 20% copied, 2.5 GB of 10.0 GB")
    lines.should contain("vda: 50% copied, 5.0 GB of 10.0 GB")
    lines.should contain("vda is copied, switching web-01 over to the copy")
    lines.count(&.starts_with?("vdb: ")).should eq(3)
    lines.none?(&.includes?("100% copied")).should be_true
  end

  it "keeps trying the switch while libvirt says the copy isn't ready yet" do
    harness = import_harness(pivot_busy: 2)
    harness.host.import_domain(spec_for(harness), harness.reporter)
    pivots = harness.runner.calls.select { |call| call.args.includes?("blockjob") && call.args.includes?("--pivot") }
    pivots.map(&.args[4]).should eq(["vda", "vda", "vda", "vdb"])
    harness.reporter.lines.count(&.includes?("vda is copied")).should eq(1)
  end

  it "fails, aborts and removes the partial copy when the copy job disappears" do
    harness = import_harness(vanishes: true)
    expect_raises(Hotdish::Host::Error, /the copy of vda on web-01 stopped before it finished/) do
      harness.host.import_domain(spec_for(harness), harness.reporter)
    end
    harness.runner.calls.any? { |call| call.args.includes?("--abort") && call.args.includes?("vda") }.should be_true
    File.exists?(Hotdish::Paths.disk("web-01")).should be_false
    harness.runner.calls.none? { |call| call.args.includes?("blockcopy") && call.args.includes?("vdb") }.should be_true
  end

  it "puts the setup it came with back and starts it again" do
    harness = import_harness
    harness.host.import_revert("web-01", "<domain><name>web-01</name></domain>")
    defined(harness).last.should eq("<domain><name>web-01</name></domain>")
    harness.runner.ran?("virsh", "-c", "qemu:///system", "destroy", "web-01").should be_true
    harness.runner.ran?("virsh", "-c", "qemu:///system", "start", "web-01").should be_true
  end

  it "puts the vm back on the copies it already made when a copy fails" do
    harness = import_harness(blockcopy_fails: true)
    expect_raises(Hotdish::Host::Error, /no space/) do
      harness.host.import_domain(spec_for(harness), harness.reporter)
    end
    File.exists?(Hotdish::Paths.data_disk("web-01", "data")).should be_false
    put_back = XML.parse(defined(harness).last)
    put_back.xpath_node("/domain/devices/disk[target/@dev='vda']/source").not_nil!["file"].should eq(Hotdish::Paths.disk("web-01"))
    put_back.xpath_node("/domain/devices/disk[target/@dev='vdb']/source").not_nil!["dev"].should eq("/dev/vg0/web-01-data")
    put_back.xpath_node("/domain/devices/graphics").not_nil!["type"].should eq("spice")
    harness.runner.ran?("virsh", "-c", "qemu:///system", "shutdown", "web-01").should be_false
  end

  it "refuses a vm that changed since the look" do
    harness = import_harness
    spec = spec_for(harness).copy_with(uuid: "something-else")
    expect_raises(Hotdish::Host::Error, /changed since/) do
      harness.host.import_domain(spec, harness.reporter)
    end
    harness.runner.calls.none? { |call| call.args.includes?("blockcopy") }.should be_true
  end
end
