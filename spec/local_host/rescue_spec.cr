require "../spec_helper"
require "yaml"
require "xml"
require "./support/scripted_runner"
require "../../src/hotdish/local_host/local_host"

module RescueSpecs
  X86 = SpecSupport.fixture("local_host/dumpxml_web01_inactive.xml").gsub("@SOURCE@", "/var/lib/hotdish/host/disks/web01.qcow2")
  ARM = SpecSupport.fixture("local_host/dumpxml_arm64_inactive.xml")

  class Rig
    getter runner = SpecSupport::ScriptedRunner.new
    getter host : Hotdish::LocalHost
    getter reporter = Hotdish::Jobs::MemoryReporter.new
    property state : String = "shut off"
    property defined : String
    property console : String = ""
    property autostart : Bool = true

    def initialize(original : String = X86)
      root = SpecSupport.tmpdir
      Hotdish::Paths.root = root
      @defined = original.gsub("/var/lib/hotdish", root)
      Dir.mkdir_p(Hotdish::Paths.images)
      Dir.mkdir_p(Hotdish::Paths.disks)
      File.write(File.join(Hotdish::Paths.images, "noble.img"), "image")
      File.write(Hotdish::Paths.disk("web01"), "disk")
      @host = Hotdish::LocalHost.new(1_i64, "local")
      @host.poll_interval = 0.seconds
      @host.progress_interval = 0.seconds
      @host.rescue_shutdown_wait = 10.milliseconds
      Hotdish::Shell.runner = @runner
      install
    end

    def spec(path : String = File.join(Hotdish::Paths.images, "noble.img")) : Hotdish::HostTypes::RescueSpec
      image = Hotdish::HostTypes::ImageSpec.new("ubuntu-24.04", path, "ubuntu24.04", "ubuntu", "amd64", "ubuntu", "qemu-guest-agent")
      network = Hotdish::HostTypes::NetworkSpec.new("", "52:54:00:aa:bb:01", "10.0.0.5", 24, "10.0.0.1", ["1.1.1.1"])
      Hotdish::HostTypes::RescueSpec.new("ubuntu", "abcd-efgh-jkmn-pqrs", ["ssh-ed25519 AAAAkey laptop"], image, network, "kvm")
    end

    def virsh(sub : String) : Array(SpecSupport::ScriptedRunner::Call)
      runner.calls.select { |call| call.command == "virsh" && call.args[2]? == sub }
    end

    private def install : Nil
      runner.handle do |command, args, input|
        next unless command == "virsh"
        case args[2]?
        when "dumpxml"
          SpecSupport::ScriptedRunner.result(@defined)
        when "define"
          @defined = input.to_s
          SpecSupport::ScriptedRunner.result("Domain 'web01' defined\n")
        when "domstate"
          SpecSupport::ScriptedRunner.result("#{@state}\n")
        when "dominfo"
          SpecSupport::ScriptedRunner.result("Name:           web01\nUUID:           a0916f9c-947b-4d33-92ca-299ca7b9e78b\nState:          #{@state}\nCPU(s):         2\nMax memory:     2097152 KiB\nUsed memory:    2097152 KiB\nPersistent:     yes\nAutostart:      #{@autostart ? "enable" : "disable"}\n")
        when "domiflist"
          SpecSupport::ScriptedRunner.result("")
        when "start"
          @state = "running"
          SpecSupport::ScriptedRunner.result("Domain 'web01' started\n")
        when "shutdown", "destroy"
          @state = "shut off"
          SpecSupport::ScriptedRunner.result
        end
      end
      runner.handle do |command, args, _|
        index = args.index("console-read")
        next unless index
        SpecSupport::ScriptedRunner.result(@console, "#{@console.bytesize}\n", 0)
      end
      runner.handle do |command, args, _|
        next unless command == "cloud-localds"
        user_data = File.read(args[-2])
        marker = user_data[/hotdish-rescue-ready-[a-f0-9]+/]
        @console = "[    9.1] cloud-init[650]: #{marker}\r\n"
        File.write(args[-3], "iso")
        SpecSupport::ScriptedRunner.result
      end
      runner.handle do |command, args, _|
        next unless command == "cp"
        File.write(args[-1], File.read(args[-2]))
        SpecSupport::ScriptedRunner.result
      end
      runner.handle do |command, args, _|
        next unless command == "qemu-img" && args[0] == "info"
        SpecSupport::ScriptedRunner.result(%({"format": "qcow2", "virtual-size": 3758096384}))
      end
    end
  end
end

describe Hotdish::LocalHost::RescueXml do
  it "swaps every disk for the rescue disk and seed and keeps the rest of the vm" do
    xml = Hotdish::LocalHost::RescueXml.build(RescueSpecs::X86, "/r/rescue.qcow2", "/r/seed.iso", "/r/VARS.fd")
    document = XML.parse(xml)
    disks = document.xpath_nodes("/domain/devices/disk")
    disks.size.should eq(2)
    disks[0]["device"].should eq("disk")
    disks[0].xpath_node("source").not_nil!["file"].should eq("/r/rescue.qcow2")
    disks[0].xpath_node("target").not_nil!["dev"].should eq("vda")
    disks[1]["device"].should eq("cdrom")
    disks[1].xpath_node("source").not_nil!["file"].should eq("/r/seed.iso")
    disks[1].xpath_node("target").not_nil!["bus"].should eq("sata")
    xml.should_not contain("web01.qcow2")
    document.xpath_node("/domain/uuid").not_nil!.content.should eq("a0916f9c-947b-4d33-92ca-299ca7b9e78b")
    document.xpath_node("/domain/on_reboot").not_nil!.content.should eq("destroy")
    document.xpath_node("/domain/on_crash").not_nil!.content.should eq("destroy")
    document.xpath_node("/domain/os/nvram").should be_nil
    document.xpath_nodes("/domain/os/boot").size.should eq(1)
  end

  it "gives a uefi vm its own throwaway nvram and keeps the scsi cdrom on arm64" do
    xml = Hotdish::LocalHost::RescueXml.build(RescueSpecs::ARM, "/r/rescue.qcow2", "/r/seed.iso", "/r/VARS.fd")
    document = XML.parse(xml)
    nvram = document.xpath_node("/domain/os/nvram").not_nil!
    nvram.content.should eq("/r/VARS.fd")
    nvram["template"].should eq("/usr/share/AAVMF/AAVMF_VARS.ms.fd")
    document.xpath_node("/domain/os/loader").not_nil!.content.should eq("/usr/share/AAVMF/AAVMF_CODE.ms.fd")
    cdrom = document.xpath_nodes("/domain/devices/disk").find { |disk| disk["device"] == "cdrom" }.not_nil!
    cdrom.xpath_node("target").not_nil!["bus"].should eq("scsi")
    document.xpath_node("/domain/on_reboot").not_nil!.content.should eq("destroy")
    document.xpath_nodes("/domain/devices/controller[@type='scsi']").size.should eq(1)
    document.xpath_node("/domain/devices/interface/mac").not_nil!["address"].should_not be_empty
  end

  it "builds the vm's own disk as vdb for a live attach" do
    disk = Hotdish::LocalHost::RescueXml.disk_device(RescueSpecs::ARM, "vdb", "/var/lib/hotdish/host/disks/web02.qcow2")
    node = XML.parse(disk).first_element_child.not_nil!
    node.xpath_node("source").not_nil!["file"].should eq("/var/lib/hotdish/host/disks/web02.qcow2")
    node.xpath_node("target").not_nil!["dev"].should eq("vdb")
    node.xpath_node("target").not_nil!["bus"].should eq("virtio")
    disk.should_not contain("<address")
  end

  it "tells a rescue definition apart from a normal one" do
    Hotdish::Paths.root = "/var/lib/hotdish"
    Hotdish::LocalHost::RescueXml.rescue?(RescueSpecs::X86).should be_false
    rescue_xml = Hotdish::LocalHost::RescueXml.build(RescueSpecs::X86, "/var/lib/hotdish/host/rescue/web01/rescue.qcow2", "/var/lib/hotdish/host/rescue/web01/seed.iso", "/x")
    Hotdish::LocalHost::RescueXml.rescue?(rescue_xml).should be_true
  end
end

describe Hotdish::LocalHost::RescueSeed do
  it "sets a console password and the keys without touching ssh passwords or packages" do
    rig = RescueSpecs::Rig.new
    rendered = Hotdish::LocalHost::RescueSeed.render("web01", rig.spec, "abc123")
    data = YAML.parse(rendered[:user_data])
    data["hostname"].as_s.should eq("web01-rescue")
    data["ssh_pwauth"].as_bool.should be_false
    data["package_update"].as_bool.should be_false
    user = data["users"].as_a.first
    user["name"].as_s.should eq("ubuntu")
    user["lock_passwd"].as_bool.should be_false
    user["ssh_authorized_keys"].as_a.map(&.as_s).should eq(["ssh-ed25519 AAAAkey laptop"])
    data["chpasswd"]["users"].as_a.first["password"].as_s.should eq("abcd-efgh-jkmn-pqrs")
    data["chpasswd"]["expire"].as_bool.should be_false
    data["final_message"].as_s.should eq("hotdish-rescue-ready-abc123")
    data["write_files"].as_a.first["content"].as_s.should contain("/dev/vdb")
    YAML.parse(rendered[:meta_data])["instance-id"].as_s.should eq("hotdish-rescue-web01-abc123")
    YAML.parse(rendered[:network_config])["ethernets"]["eth0"]["addresses"].as_a.first.as_s.should eq("10.0.0.5/24")
  end

  it "refuses an ipv4 prefix longer than 32 and takes an ipv6 one up to 128" do
    rig = RescueSpecs::Rig.new
    spec = rig.spec
    base = spec.network.not_nil!
    expect_raises(Hotdish::Host::Error, /isn't a valid prefix length/) do
      Hotdish::LocalHost::RescueSeed.render("web01", spec.copy_with(network: base.copy_with(prefix: 64)), "abc123")
    end
    Hotdish::LocalHost::RescueSeed.render("web01", spec.copy_with(network: base.copy_with(prefix: 32)), "abc123")
    v6 = base.copy_with(address: "2001:db8::5", gateway: "2001:db8::1", prefix: 64)
    Hotdish::LocalHost::RescueSeed.render("web01", spec.copy_with(network: v6), "abc123")
    expect_raises(Hotdish::Host::Error, /isn't a valid prefix length/) do
      Hotdish::LocalHost::RescueSeed.render("web01", spec.copy_with(network: v6.copy_with(prefix: 129)), "abc123")
    end
  end

  it "refuses a password it didn't make" do
    rig = RescueSpecs::Rig.new
    expect_raises(Hotdish::Host::Error) { Hotdish::LocalHost::RescueSeed.render("web01", rig.spec.copy_with(password: "a\"b: c"), "abc123") }
  end
end

describe "LocalHost rescue" do
  it "saves the normal settings, boots the rescue system and attaches the vm disk after it is up" do
    rig = RescueSpecs::Rig.new
    original = rig.defined
    returned = rig.host.rescue_enter("web01", rig.spec, rig.reporter)
    returned.should eq(original)
    File.read(Hotdish::RescueState.domain_file("web01")).should eq(original)
    Hotdish::RescueState.active?("web01").should be_true
    rig.defined.should contain(File.join(Hotdish::RescueState.dir("web01"), "rescue.qcow2"))
    rig.runner.ran?("virsh", "-c", "qemu:///system", "autostart", "--disable", "web01").should be_true
    rig.runner.ran?("qemu-img", "create", "-f", "qcow2", "-F", "qcow2", "-b").should be_true
    attach = rig.virsh("attach-device").first
    attach.args.should eq(["-c", "qemu:///system", "attach-device", "web01", "/dev/stdin", "--live"])
    attach.input.to_s.should contain(Hotdish::Paths.disk("web01"))
    attach.input.to_s.should contain("dev=\"vdb\"")
    start_index = rig.runner.calls.index { |call| call.args[2]? == "start" }.not_nil!
    attach_index = rig.runner.calls.index { |call| call.args[2]? == "attach-device" }.not_nil!
    (attach_index > start_index).should be_true
    File.exists?(File.join(Hotdish::RescueState.dir("web01"), "user-data")).should be_false
    rig.reporter.lines.should contain("the rescue system is up")
  end

  it "refuses while the vm is running and leaves it alone" do
    rig = RescueSpecs::Rig.new
    rig.state = "running"
    expect_raises(Hotdish::Host::Error, /still running/) { rig.host.rescue_enter("web01", rig.spec, rig.reporter) }
    rig.virsh("define").should be_empty
    Hotdish::RescueState.active?("web01").should be_false
  end

  it "says plainly when the image isn't on the host" do
    rig = RescueSpecs::Rig.new
    expect_raises(Hotdish::Host::Error, /isn't on local yet/) { rig.host.rescue_enter("web01", rig.spec("/nowhere.img"), rig.reporter) }
    rig.virsh("define").should be_empty
  end

  it "starts the rescue system again when the firmware resets it on a first boot" do
    rig = RescueSpecs::Rig.new
    starts = 0
    ready = ""
    rig.runner.handle do |command, args, _|
      next unless command == "virsh" && args[2]? == "start"
      starts += 1
      if starts == 1
        ready = rig.console
        rig.console = "BdsDxe: starting Boot0001\r\nReset System\r\n"
        rig.state = "shut off"
      else
        rig.console = ready
        rig.state = "running"
      end
      SpecSupport::ScriptedRunner.result
    end
    rig.host.rescue_enter("web01", rig.spec, rig.reporter)
    starts.should eq(2)
    rig.reporter.lines.any?(&.includes?("restarted while starting up")).should be_true
  end

  it "shuts the rescue system down, puts the settings back and starts the vm" do
    rig = RescueSpecs::Rig.new
    original = rig.defined
    rig.host.rescue_enter("web01", rig.spec, rig.reporter)
    rig.runner.calls.clear
    rig.host.rescue_leave("web01", nil, true, rig.reporter)
    rig.defined.should eq(original)
    rig.runner.ran?("virsh", "-c", "qemu:///system", "shutdown", "web01").should be_true
    rig.runner.ran?("virsh", "-c", "qemu:///system", "autostart", "web01").should be_true
    rig.runner.ran?("virsh", "-c", "qemu:///system", "start", "web01").should be_true
    Dir.exists?(Hotdish::RescueState.dir("web01")).should be_false
  end

  it "uses the panel's copy when the host lost its own and does nothing when there is nothing to undo" do
    rig = RescueSpecs::Rig.new
    original = rig.defined
    rig.host.rescue_enter("web01", rig.spec, rig.reporter)
    File.delete(Hotdish::RescueState.domain_file("web01"))
    rig.host.rescue_leave("web01", original, false, rig.reporter)
    rig.defined.should eq(original)
    rig.runner.calls.clear
    rig.host.rescue_leave("web01", nil, false, rig.reporter)
    rig.virsh("define").should be_empty
  end

  it "won't put back settings that point at a missing disk" do
    rig = RescueSpecs::Rig.new
    rig.host.rescue_enter("web01", rig.spec, rig.reporter)
    File.delete(Hotdish::Paths.disk("web01"))
    expect_raises(Hotdish::Host::Error, /is missing/) { rig.host.rescue_leave("web01", nil, true, rig.reporter) }
    Hotdish::RescueState.active?("web01").should be_true
  end
end
