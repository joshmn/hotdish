require "../spec_helper"
require "xml"
require "./support/harness"

private class InPlaceRig
  getter harness : SpecSupport::Harness
  getter source : String
  property saved : String
  property live : String
  property up : Bool = true
  property delete_fails : Bool = false
  property take_fails : Bool = false
  property stat_row : String = "1|regular file\n"
  property devices : String = "64\n64\n"
  getter events = [] of String
  property snapshot : String? = nil
  property snapshot_layer : String? = nil

  def initialize
    @harness = SpecSupport::Harness.new("running")
    folder = File.join(File.realpath(@harness.root), "images")
    Dir.mkdir_p(folder)
    Dir.mkdir_p(Hotdish::Paths.disks)
    @source = File.join(folder, "web-01.qcow2")
    File.write(@source, "the disk")
    document = XML.parse(SpecSupport.fixture("local_host/dumpxml_foreign.xml").gsub("/var/lib/libvirt/images/web-01.qcow2", @source))
    document.xpath_node("/domain/devices/disk[target/@dev='vdb']").not_nil!.unlink
    @saved = document.to_xml
    @live = @saved
    script
  end

  def host : Hotdish::LocalHost
    @harness.host
  end

  def target : String
    Hotdish::Paths.disk("web-01")
  end

  def import : String
    disks = [Hotdish::HostTypes::ImportDiskSpec.new("vda", target, 1024_i64, source)]
    spec = Hotdish::HostTypes::ImportSpec.new("web-01", "a0916f9c-947b-4d33-92ca-299ca7b9e78b", disks, false)
    host.import_domain(spec, @harness.reporter)
  end

  def saved_path : String
    XML.parse(saved).xpath_node("/domain/devices/disk[target/@dev='vda']/source").not_nil!["file"]
  end

  def shut_off : Nil
    @up = false
  end

  private def state : String
    @up ? "running" : "shut off"
  end

  private def script : Nil
    @harness.runner.handle do |command, args, input|
      next unless command == "virsh"
      if @events.includes?("undefine") && args[2]?.in?("destroy", "domblklist", "undefine")
        next SpecSupport::ScriptedRunner.result("", "Domain not found", 1)
      end
      case args[2]?
      when "dominfo"
        SpecSupport::ScriptedRunner.result(SpecSupport.fixture("local_host/dominfo_running.txt").gsub("hdl-t3", "web-01").gsub(/^State:(\s+)running/m, "State:\\1#{state}"))
      when "domstate"
        SpecSupport::ScriptedRunner.result("#{state}\n")
      when "dumpxml"
        SpecSupport::ScriptedRunner.result(args.includes?("--inactive") || !@up ? @saved : @live)
      when "domblklist"
        SpecSupport::ScriptedRunner.result(" Type   Device   Target   Source\n---\n file   disk     vda      #{snapshot_layer || (@up ? source : saved_path)}\n")
      when "snapshot-list"
        SpecSupport::ScriptedRunner.result("#{@snapshot}\n")
      when "snapshot-create-as"
        layer = args.find!(&.starts_with?("vda,file="))[/file=([^,]+)/, 1]
        File.write(layer, "changes")
        @snapshot = args[args.index!("--name") + 1]
        @snapshot_layer = layer
        @saved = @saved.gsub(source, layer)
        SpecSupport::ScriptedRunner.result
      when "snapshot-dumpxml"
        SpecSupport::ScriptedRunner.result("<domainsnapshot><name>#{@snapshot}</name><creationTime>1700000000</creationTime><state>disk-snapshot</state><disks><disk name='vda' snapshot='external' type='file'><driver type='qcow2'/><source file='#{@snapshot_layer}'/></disk></disks></domainsnapshot>")
      when "snapshot-delete"
        @snapshot = nil
        SpecSupport::ScriptedRunner.result
      when "blockjob"
        next SpecSupport::ScriptedRunner.result("Active Block Commit: [100 %]\n") if args.includes?("--info")
        @snapshot_layer = nil if args.includes?("--pivot")
        SpecSupport::ScriptedRunner.result
      when "domblkinfo"
        SpecSupport::ScriptedRunner.result("Capacity:       10737418240\nAllocation:     1\nPhysical:       1\n")
      when "define"
        @saved = input.not_nil!
        @events << "define"
        SpecSupport::ScriptedRunner.result
      when "start"
        @up = true
        @live = @saved
        @events << "start"
        SpecSupport::ScriptedRunner.result
      when "destroy"
        @up = false
        @events << "destroy"
        SpecSupport::ScriptedRunner.result
      when "undefine"
        @events << "undefine"
        SpecSupport::ScriptedRunner.result
      end
    end
    @harness.runner.handle do |command, args, _|
      next unless command == "stat"
      SpecSupport::ScriptedRunner.result(args[1] == "%d" ? @devices : @stat_row)
    end
    @harness.runner.handle do |_, args, _|
      index = args.index("outside-vm-disk")
      next unless index
      @events << args[index + 1]
      if args[index + 1] == "delete"
        next SpecSupport::ScriptedRunner.result("", "hotdish-helper: disk is busy", 1) if @delete_fails
        File.delete(args[index + 3])
      end
      SpecSupport::ScriptedRunner.result
    end
    @harness.runner.handle do |command, args, _|
      index = args.index("take-vm-disk")
      next unless index
      @events << "take"
      next SpecSupport::ScriptedRunner.result("", "hotdish-helper: it's open in process 12, not touching it\n", 2) if @take_fails
      File.rename(args[index + 2], File.join(Hotdish::Paths.disks, args[index + 3]))
      SpecSupport::ScriptedRunner.result
    end
  end
end

describe "bringing a VM in with its disk in place" do
  it "copies nothing, doesn't touch the running VM and leaves the disk where it is" do
    rig = InPlaceRig.new
    rig.import
    rig.harness.runner.calls.none? { |call| call.args.includes?("blockcopy") || call.command == "qemu-img" }.should be_true
    rig.events.should_not contain("take")
    rig.events.should_not contain("destroy")
    rig.saved_path.should eq(rig.source)
    File.read(rig.source).should eq("the disk")
    File.exists?(rig.target).should be_false
    Hotdish::DiskPlaces.for("web-01").map(&.source).should eq([rig.source])
  end

  it "keeps a qcow2 disk in place on any filesystem and says why others need a copy" do
    rig = InPlaceRig.new
    rig.devices = "64\n65\n"
    rig.host.import_survey(["web-01"]).looks.first.disks.first.in_place.should be_true
    rig.stat_row = "2|regular file\n"
    rig.host.import_survey(["web-01"]).looks.first.disks.first.in_place.should be_false
    rig.stat_row = "1|regular file\n"
    rig.live = rig.saved.gsub("type='qcow2'", "type='raw'").gsub("type=\"qcow2\"", "type=\"raw\"")
    rig.host.import_survey(["web-01"]).looks.first.disks.first.copy_reason.not_nil!.should contain("raw")
  end

  it "refuses when the disk can't stay in place anymore" do
    rig = InPlaceRig.new
    rig.stat_row = "2|regular file\n"
    expect_raises(Hotdish::Host::Error, /can't stay in place/) { rig.import }
    rig.events.should be_empty
    Hotdish::DiskPlaces.for("web-01").should be_empty
  end

  it "moves the disk the next time Hot Dish starts the VM, before the start" do
    rig = InPlaceRig.new
    rig.import
    rig.shut_off
    rig.events.clear
    rig.host.power("web-01", Hotdish::HostTypes::PowerAction::Start)
    rig.events.should eq(["define", "take", "start"])
    File.read(rig.target).should eq("the disk")
    File.exists?(rig.source).should be_false
    rig.saved_path.should eq(rig.target)
    Hotdish::DiskPlaces.for("web-01").should be_empty
  end

  it "starts the VM on the old path when the disk can't move" do
    rig = InPlaceRig.new
    rig.import
    rig.shut_off
    rig.take_fails = true
    rig.host.power("web-01", Hotdish::HostTypes::PowerAction::Start)
    rig.events.last.should eq("start")
    rig.saved_path.should eq(rig.source)
    File.read(rig.source).should eq("the disk")
    Hotdish::DiskPlaces.for("web-01").map(&.stays).should eq([true])
    rig.shut_off
    rig.events.clear
    rig.host.power("web-01", Hotdish::HostTypes::PowerAction::Start)
    rig.events.should eq(["start"])
  end

  it "leaves a disk on another filesystem where it is for good" do
    rig = InPlaceRig.new
    rig.devices = "64\n65\n"
    rig.import
    rig.shut_off
    rig.events.clear
    rig.host.power("web-01", Hotdish::HostTypes::PowerAction::Start)
    rig.events.should eq(["start"])
    rig.saved_path.should eq(rig.source)
    Hotdish::DiskPlaces.for("web-01").map(&.stays).should eq([true])
  end

  it "finishes a move that was cut off after the file moved" do
    rig = InPlaceRig.new
    rig.import
    rig.shut_off
    File.rename(rig.source, rig.target)
    rig.events.clear
    rig.host.power("web-01", Hotdish::HostTypes::PowerAction::Start)
    rig.events.should eq(["define", "start"])
    rig.saved_path.should eq(rig.target)
  end

  it "grows the disk at its old path while the VM runs" do
    rig = InPlaceRig.new
    rig.import
    rig.host.grow_disk("web-01", 40_i64)
    rig.harness.runner.ran?("virsh", "-c", "qemu:///system", "blockresize", "web-01", "vda").should be_true
    rig.harness.runner.calls.none? { |call| call.command == "qemu-img" }.should be_true
    Hotdish::DiskPlaces.for("web-01").first.bytes.should eq(40_i64 * 1024 * 1024 * 1024)
    expect_raises(Hotdish::Host::Error, /only grow/) { rig.host.grow_disk("web-01", 5_i64) }
  end

  it "puts snapshot layers in Hot Dish's folder and merges them back into the old path" do
    rig = InPlaceRig.new
    rig.import
    name = "hd-20261203T030405Z"
    rig.host.create_snapshot("web-01", name, "")
    layer = "#{rig.target}.#{name}"
    rig.snapshot_layer.should eq(layer)
    rig.host.delete_snapshot("web-01", name, rig.harness.reporter)
    commit = rig.harness.runner.calls.find! { |call| call.args.includes?("blockcommit") }
    commit.args[commit.args.index!("--base") + 1].should eq(rig.source)
    File.exists?(layer).should be_false
    File.read(rig.source).should eq("the disk")
  end

  it "doesn't move the disk while a snapshot sits on it" do
    rig = InPlaceRig.new
    rig.import
    rig.host.create_snapshot("web-01", "hd-20261203T030405Z", "")
    rig.shut_off
    rig.events.clear
    rig.host.power("web-01", Hotdish::HostTypes::PowerAction::Start)
    rig.events.should eq(["start"])
    Hotdish::DiskPlaces.for("web-01").map(&.stays).should eq([false])
  end

  it "won't restore over a disk outside its folder" do
    rig = InPlaceRig.new
    rig.import
    expect_raises(Hotdish::Host::Error, /Shut web-01 down/) { rig.host.disk_settler.need_home!("web-01") }
    rig.devices = "64\n65\n"
    rig.shut_off
    expect_raises(Hotdish::Host::Error, /Restore it as a new VM/) { rig.host.disk_settler.need_home!("web-01") }
  end

  it "describes the disk for a move to another host under the name Hot Dish uses" do
    rig = InPlaceRig.new
    rig.import
    file = rig.host.move_source("web-01").files.first
    file.name.should eq("web-01.qcow2")
    file.path.should eq(rig.source)
    file.format.should eq("qcow2")
  end

  it "puts the old setup back on the moved disk" do
    rig = InPlaceRig.new
    fallback = rig.import
    rig.shut_off
    rig.host.power("web-01", Hotdish::HostTypes::PowerAction::Start)
    rig.host.import_revert("web-01", fallback)
    rig.saved_path.should eq(rig.target)
    rig.saved.should contain("spice")
    rig.events.last.should eq("start")
  end

  it "deletes the disk with the VM instead of leaving it behind" do
    rig = InPlaceRig.new
    rig.import
    rig.host.remove_domain("web-01")
    File.exists?(rig.source).should be_false
    File.exists?(rig.target).should be_false
    Hotdish::DiskPlaces.for("web-01").should be_empty
  end

  it "deletes a disk that stayed on another filesystem" do
    rig = InPlaceRig.new
    rig.devices = "64\n65\n"
    rig.import
    rig.host.remove_domain("web-01")
    rig.events.last(2).should eq(["undefine", "delete"])
    File.exists?(rig.source).should be_false
    Hotdish::DiskPlaces.for("web-01").should be_empty
  end

  it "reports undeleted disks and refuses to delete a path it can no longer verify" do
    rig = InPlaceRig.new
    rig.devices = "64\n65\n"
    rig.delete_fails = true
    rig.import
    error = expect_raises(Hotdish::Host::Error, /disk is busy/) { rig.host.remove_domain("web-01") }
    error.message.to_s.should contain(rig.source)
    Hotdish::DiskPlaces.for("web-01").map(&.source).should eq([rig.source])

    rig.delete_fails = false
    File.write(rig.source, "another disk")
    expect_raises(Hotdish::Host::Error, /can't verify/) { rig.host.remove_domain("web-01") }
    File.read(rig.source).should eq("another disk")
    rig.events.count("delete").should eq(1)

    File.delete(rig.source)
    rig.host.remove_domain("web-01")
    Hotdish::DiskPlaces.for("web-01").should be_empty
  end

  it "never deletes an old path the VM no longer uses" do
    rig = InPlaceRig.new
    rig.devices = "64\n65\n"
    rig.import
    Hotdish::DiskPlaces.save("web-01", [Hotdish::DiskPlace.new("vda", "/somewhere/else.qcow2", rig.target, 1_i64, true)])
    rig.host.remove_domain("web-01")
    rig.events.should_not contain("delete")
    File.read(rig.source).should eq("the disk")
  end
end
