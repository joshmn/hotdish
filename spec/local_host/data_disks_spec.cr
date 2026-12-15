require "../spec_helper"
require "./support/scripted_runner"
require "../../src/hotdish/local_host/local_host"

module DataDiskSpecs
  class Rig
    getter runner = SpecSupport::ScriptedRunner.new
    getter host : Hotdish::LocalHost
    property state : String = "running"
    property config_rows : String
    property live_rows : String
    property hot_add_fails : Bool = false
    property snapshot_names : String = ""
    property detach_sticks : Bool = false
    getter attached = [] of {Array(String), String}

    def initialize(cdrom_target : String = "sda")
      Hotdish::Paths.root = SpecSupport.tmpdir
      Dir.mkdir_p(Hotdish::Paths.disks)
      @config_rows = rows([{"disk", "vda", Hotdish::Paths.disk("web01")}, {"cdrom", cdrom_target, "-"}])
      @live_rows = @config_rows
      @host = Hotdish::LocalHost.new(1_i64, "local")
      @host.poll_interval = 0.seconds
      @host.data_disk_detach_wait = 20.milliseconds
      Hotdish::Shell.runner = @runner
      install
    end

    def rows(entries : Array({String, String, String})) : String
      lines = [" Type   Device   Target   Source", "------------------------------------------------"]
      entries.each { |(device, target, source)| lines << " file   #{device}   #{target}   #{source}" }
      lines.join("\n") + "\n"
    end

    private def install : Nil
      runner.handle do |command, args, input|
        next unless command == "virsh"
        case args[2]?
        when "domstate"
          SpecSupport::ScriptedRunner.result("#{@state}\n")
        when "domblklist"
          SpecSupport::ScriptedRunner.result(args.includes?("--inactive") ? @config_rows : @live_rows)
        when "snapshot-list"
          SpecSupport::ScriptedRunner.result(@snapshot_names)
        when "attach-device"
          @attached << {args, input.to_s}
          if @hot_add_fails && args.includes?("--live")
            SpecSupport::ScriptedRunner.result("", "error: internal error: unable to execute QEMU command 'device_add'", 1)
          else
            SpecSupport::ScriptedRunner.result("Device attached successfully\n")
          end
        when "detach-disk"
          @live_rows = rows([{"disk", "vda", Hotdish::Paths.disk("web01")}]) if args.includes?("--live") && !@detach_sticks
          SpecSupport::ScriptedRunner.result("Disk detached successfully\n")
        when "blockresize"
          SpecSupport::ScriptedRunner.result("Block device '#{args[4]}' is resized\n")
        end
      end
      runner.handle do |command, args, _|
        next unless command == "qemu-img"
        case args[0]?
        when "create"
          File.write(args[-2], "qcow2")
          SpecSupport::ScriptedRunner.result
        when "info"
          SpecSupport::ScriptedRunner.result(%({"format": "qcow2", "virtual-size": 5368709120}))
        when "resize"
          SpecSupport::ScriptedRunner.result("Image resized.\n")
        end
      end
    end
  end
end

describe "LocalHost extra disks" do
  it "forgets the backup checkpoint record when a disk is added, grown or removed" do
    rig = DataDiskSpecs::Rig.new
    save = -> do
      Hotdish::Backups::Checkpoints.save(Hotdish::Backups::Checkpoints::State.new("web01", "hotdish-20261201T030000Z-1", "hotdish/web01/20261201T030000Z-1/",
        Hotdish::Paths.disk("web01"), 1_i64, 0_i64, [] of Hotdish::HostTypes::ChainPiece))
    end
    save.call
    rig.host.add_data_disk("web01", Hotdish::HostTypes::DataDisk.new("data", 5_i64))
    Hotdish::Backups::Checkpoints.load("web01").should be_nil
    save.call
    rig.host.grow_data_disk("web01", Hotdish::HostTypes::DataDisk.new("data", 6_i64, "vdb"))
    Hotdish::Backups::Checkpoints.load("web01").should be_nil
    save.call
    rig.host.remove_data_disk("web01", Hotdish::HostTypes::DataDisk.new("data", 6_i64, "vdb"))
    Hotdish::Backups::Checkpoints.load("web01").should be_nil
  end

  it "creates the file, hot adds it live and in the settings, and skips taken devices including the cdrom" do
    rig = DataDiskSpecs::Rig.new(cdrom_target: "vdb")
    attach = rig.host.add_data_disk("web01", Hotdish::HostTypes::DataDisk.new("data", 5_i64))
    attach.target.should eq("vdc")
    attach.live.should be_true
    path = Hotdish::Paths.data_disk("web01", "data")
    File.exists?(path).should be_true
    rig.runner.ran?("qemu-img", "create", "-f", "qcow2", path, "5G").should be_true
    args, xml = rig.attached.first
    args.should eq(["-c", "qemu:///system", "attach-device", "web01", "/dev/stdin", "--live", "--config"])
    doc = XML.parse(xml)
    doc.xpath_node("//target").not_nil!["dev"].should eq("vdc")
    doc.xpath_node("//target").not_nil!["bus"].should eq("virtio")
    doc.xpath_node("//serial").not_nil!.content.should eq("data")
    doc.xpath_node("//source").not_nil!["file"].should eq(path)
  end

  it "falls back to the next start when the running vm won't take the disk" do
    rig = DataDiskSpecs::Rig.new
    rig.hot_add_fails = true
    attach = rig.host.add_data_disk("web01", Hotdish::HostTypes::DataDisk.new("data", 5_i64))
    attach.target.should eq("vdb")
    attach.live.should be_false
    rig.attached.map(&.[0].last).should eq(["--config", "--config"])
    rig.attached.last[0].should_not contain("--live")
  end

  it "only touches the settings of a stopped vm" do
    rig = DataDiskSpecs::Rig.new
    rig.state = "shut off"
    rig.host.add_data_disk("web01", Hotdish::HostTypes::DataDisk.new("data", 5_i64)).live.should be_false
    rig.attached.map(&.[0][5..]).should eq([["--config"]])
  end

  it "refuses names it can't use as a serial and label, and cleans up when the settings change fails" do
    rig = DataDiskSpecs::Rig.new
    expect_raises(Hotdish::Host::Error, /1 to 12 lowercase/) { rig.host.add_data_disk("web01", Hotdish::HostTypes::DataDisk.new("../x", 5_i64)) }
    rig.state = "shut off"
    rig.runner.handle do |command, args, _|
      next unless command == "virsh" && args[2]? == "attach-device"
      SpecSupport::ScriptedRunner.result("", "error: device busy", 1)
    end
    expect_raises(Hotdish::Host::Error, /device busy/) { rig.host.add_data_disk("web01", Hotdish::HostTypes::DataDisk.new("data", 5_i64)) }
    File.exists?(Hotdish::Paths.data_disk("web01", "data")).should be_false
  end

  it "grows a live disk with blockresize and a stopped one with qemu-img" do
    rig = DataDiskSpecs::Rig.new
    path = Hotdish::Paths.data_disk("web01", "data")
    File.write(path, "qcow2")
    rig.live_rows = rig.rows([{"disk", "vda", Hotdish::Paths.disk("web01")}, {"disk", "vdb", path}])
    rig.host.grow_data_disk("web01", Hotdish::HostTypes::DataDisk.new("data", 10_i64, "vdb")).should be_true
    rig.runner.ran?("virsh", "-c", "qemu:///system", "blockresize", "web01", "vdb", "10485760KiB").should be_true
    expect_raises(Hotdish::Host::Error, /can only grow/) { rig.host.grow_data_disk("web01", Hotdish::HostTypes::DataDisk.new("data", 2_i64)) }
    rig.state = "shut off"
    rig.host.grow_data_disk("web01", Hotdish::HostTypes::DataDisk.new("data", 10_i64)).should be_false
    rig.runner.ran?("qemu-img", "resize", path, (10_i64 * 1024 * 1024 * 1024).to_s).should be_true
    rig.snapshot_names = "hd-20261201T120000Z\n"
    expect_raises(Hotdish::Host::Error, /has snapshots/) { rig.host.grow_data_disk("web01", Hotdish::HostTypes::DataDisk.new("data", 12_i64)) }
  end

  it "detaches live first, then from the settings, then deletes the file" do
    rig = DataDiskSpecs::Rig.new
    path = Hotdish::Paths.data_disk("web01", "data")
    File.write(path, "qcow2")
    rig.live_rows = rig.rows([{"disk", "vda", Hotdish::Paths.disk("web01")}, {"disk", "vdb", path}])
    rig.config_rows = rig.live_rows
    rig.host.remove_data_disk("web01", Hotdish::HostTypes::DataDisk.new("data", 5_i64))
    detaches = rig.runner.calls.select { |call| call.command == "virsh" && call.args[2]? == "detach-disk" }.map(&.args[3..])
    detaches.should eq([["web01", "vdb", "--live"], ["web01", "vdb", "--config"]])
    File.exists?(path).should be_false
  end

  it "keeps everything when the running vm won't let go of the disk" do
    rig = DataDiskSpecs::Rig.new
    path = Hotdish::Paths.data_disk("web01", "data")
    File.write(path, "qcow2")
    rig.live_rows = rig.rows([{"disk", "vda", Hotdish::Paths.disk("web01")}, {"disk", "vdb", path}])
    rig.config_rows = rig.live_rows
    rig.detach_sticks = true
    expect_raises(Hotdish::Host::Error, "web01 didn't let go of data, so nothing was removed. unmount it inside web01 and try again, or shut web01 down first") do
      rig.host.remove_data_disk("web01", Hotdish::HostTypes::DataDisk.new("data", 5_i64))
    end
    File.exists?(path).should be_true
    rig.runner.calls.none? { |call| call.args.includes?("--config") && call.args[2]? == "detach-disk" }.should be_true
  end

  it "hands an ordinary extra disk back to hotdish before growing it on a stopped vm" do
    rig = DataDiskSpecs::Rig.new
    path = Hotdish::Paths.data_disk("web01", "data")
    File.write(path, "qcow2")
    rig.live_rows = rig.rows([{"disk", "vda", Hotdish::Paths.disk("web01")}, {"disk", "vdb", path}])
    rig.state = "shut off"
    Hotdish::DiskOwner.uid = "someone-else"
    begin
      rig.host.grow_data_disk("web01", Hotdish::HostTypes::DataDisk.new("data", 10_i64)).should be_false
    ensure
      Hotdish::DiskOwner.uid = LibC.getuid.to_s
    end
    handed = rig.runner.calls.index { |call| call.command == "sudo" && call.args == ["-n", Hotdish::Paths.helper, "own-vm-disk", path] }
    handed.should_not be_nil
    resized = rig.runner.calls.index { |call| call.command == "qemu-img" && call.args[0] == "resize" }.not_nil!
    handed.not_nil!.should be < resized
  end

  it "leaves a running vm's extra disk with libvirt when growing it" do
    rig = DataDiskSpecs::Rig.new
    path = Hotdish::Paths.data_disk("web01", "data")
    File.write(path, "qcow2")
    rig.live_rows = rig.rows([{"disk", "vda", Hotdish::Paths.disk("web01")}, {"disk", "vdb", path}])
    Hotdish::DiskOwner.uid = "someone-else"
    begin
      rig.host.grow_data_disk("web01", Hotdish::HostTypes::DataDisk.new("data", 10_i64)).should be_true
    ensure
      Hotdish::DiskOwner.uid = LibC.getuid.to_s
    end
    rig.runner.ran?("sudo").should be_false
  end
end
