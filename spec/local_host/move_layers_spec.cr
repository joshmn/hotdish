require "xml"
require "./support/harness"
require "../../src/hotdish/local_host/move"

module LayersSpec
  SNAP = "hd-20261201T120000Z"
  GIB  = 1024_i64 * 1024 * 1024

  def self.base : String
    Hotdish::Paths.disk("web01")
  end

  def self.data : String
    Hotdish::Paths.data_disk("web01", "data")
  end

  def self.layers : Array(String)
    [base, "#{base}.#{SNAP}", data, "#{data}.#{SNAP}"]
  end

  def self.domain_xml : String
    <<-XML
      <domain type='kvm'>
        <name>web01</name>
        <uuid>a0916f9c-947b-4d33-92ca-299ca7b9e78b</uuid>
        <memory unit='KiB'>2097152</memory>
        <vcpu placement='static'>2</vcpu>
        <os><type arch='x86_64' machine='pc-q35-8.2'>hvm</type></os>
        <devices>
          <disk type='file' device='disk'>
            <driver name='qemu' type='qcow2'/>
            <source file='#{base}.#{SNAP}'/>
            <target dev='vda' bus='virtio'/>
          </disk>
          <disk type='file' device='disk'>
            <driver name='qemu' type='qcow2' discard='unmap'/>
            <source file='#{data}.#{SNAP}'/>
            <target dev='vdb' bus='virtio'/>
            <serial>data</serial>
          </disk>
          <interface type='bridge'><mac address='52:54:00:aa:bb:10'/><source bridge='br0'/><model type='virtio'/></interface>
        </devices>
      </domain>
      XML
  end

  def self.snapshot_xml : String
    <<-XML
      <domainsnapshot>
        <name>#{SNAP}</name>
        <description>before</description>
        <state>shutoff</state>
        <creationTime>1796130000</creationTime>
        <memory snapshot='no'/>
        <disks>
          <disk name='vda' snapshot='external' type='file'>
            <driver type='qcow2'/>
            <source file='#{base}.#{SNAP}'/>
          </disk>
          <disk name='vdb' snapshot='external' type='file'>
            <driver type='qcow2'/>
            <source file='#{data}.#{SNAP}'/>
          </disk>
        </disks>
        <domain type='kvm'>
          <name>web01</name>
          <uuid>a0916f9c-947b-4d33-92ca-299ca7b9e78b</uuid>
          <devices><emulator>/usr/bin/qemu-system-x86_64</emulator></devices>
        </domain>
        <inactiveDomain type='kvm'><name>web01</name></inactiveDomain>
      </domainsnapshot>
      XML
  end

  def self.backing_of(path : String) : String?
    clean = path.rchop(Hotdish::LocalHost::MOVE_STAGED)
    return nil unless clean.ends_with?(".#{SNAP}")
    clean.rchop(".#{SNAP}")
  end

  def self.info(path : String) : String
    clean = path.rchop(Hotdish::LocalHost::MOVE_STAGED)
    virtual = clean.starts_with?(data) ? GIB * 10 : GIB * 20
    backing = backing_of(path)
    backing ? %({"format": "qcow2", "virtual-size": #{virtual}, "backing-filename": "#{backing}", "full-backing-filename": "#{backing}"}) : %({"format": "qcow2", "virtual-size": #{virtual}})
  end

  def self.setup(state : String = "shut off") : SpecSupport::Harness
    harness = SpecSupport::Harness.new(state)
    Hotdish::DiskOwner.uid = "4000000"
    harness.runner.handle do |command, args, _|
      next unless command == "virsh"
      case args[2]?
      when "dumpxml"          then SpecSupport::ScriptedRunner.result(domain_xml)
      when "snapshot-list"    then SpecSupport::ScriptedRunner.result("#{SNAP}\n")
      when "snapshot-dumpxml" then SpecSupport::ScriptedRunner.result(snapshot_xml)
      when "dominfo"          then SpecSupport::ScriptedRunner.result(SpecSupport.fixture("local_host/dominfo_shutoff.txt"))
      when "domiflist"        then SpecSupport::ScriptedRunner.result("")
      end
    end
    harness.runner.handle do |command, args, _|
      next unless command == "qemu-img" && args[0] == "info"
      SpecSupport::ScriptedRunner.result(info(args.last))
    end
    harness
  end

  def self.absent(harness : SpecSupport::Harness) : Nil
    runner = harness.runner
    runner.handle do |command, args, _|
      next unless command == "virsh" && args[2]? == "dominfo"
      next if runner.calls.any? { |call| call.command == "virsh" && call.args[2]? == "define" }
      SpecSupport::ScriptedRunner.result("", "error: failed to get domain 'web01'", 1)
    end
  end

  def self.lay_out : Nil
    Dir.mkdir_p(Hotdish::Paths.disks)
    layers.each_with_index { |path, index| File.write(path, "layer #{index} " * (index + 1)) }
  end

  def self.files : Array(Hotdish::HostTypes::MoveFile)
    layers.map_with_index do |path, index|
      drive = index < 2 ? "vda" : "vdb"
      top = index.odd?
      size = File.exists?(path) ? File.size(path) : File.size(path + Hotdish::LocalHost::MOVE_STAGED)
      Hotdish::HostTypes::MoveFile.new(File.basename(path), path, size.to_i64, path.starts_with?(data) ? GIB * 10 : GIB * 20, "qcow2", drive, top ? File.basename(layers[index - 1]) : nil, top)
    end
  end

  def self.stage : Nil
    lay_out
    layers.each { |path| File.rename(path, path + Hotdish::LocalHost::MOVE_STAGED) }
  end

  def self.place_request(files : Array(Hotdish::HostTypes::MoveFile)) : Hotdish::HostTypes::MovePlace
    top = files[1]
    Hotdish::HostTypes::MovePlace.new(
      vm_name: "web01", xml: domain_xml, network: SpecSupport::Builders.spec.network, netplan: "network: {}\n",
      vcpus: 2, ram_mb: 2048_i64, uuid: "a0916f9c-947b-4d33-92ca-299ca7b9e78b", bytes: top.bytes, virtual_bytes: top.virtual_bytes,
      files: files, snapshots: [Hotdish::HostTypes::MoveSnapshot.new(SNAP, snapshot_xml)]
    )
  end
end

describe "moving a VM with extra disks and snapshots on the host" do
  after_each do
    Hotdish::DiskOwner.uid = LibC.getuid.to_s
  end

  it "lists every layer of every disk with its snapshot, after handing the files back to hotdish" do
    harness = LayersSpec.setup
    LayersSpec.lay_out
    source = harness.host.move_source("web01")
    source.files.map { |file| {file.name, file.drive, file.backing, file.top} }.should eq([
      {"web01.qcow2", "vda", nil, false},
      {"web01.qcow2.#{LayersSpec::SNAP}", "vda", "web01.qcow2", true},
      {"web01_data.qcow2", "vdb", nil, false},
      {"web01_data.qcow2.#{LayersSpec::SNAP}", "vdb", "web01_data.qcow2", true},
    ])
    source.files.map(&.bytes).should eq(LayersSpec.layers.map { |path| File.size(path).to_i64 })
    source.backing_file.should be_nil
    source.snapshots.map(&.name).should eq([LayersSpec::SNAP])
    source.snapshots.first.xml.should contain("<creationTime>1796130000</creationTime>")
    calls = harness.runner.calls
    reclaims = calls.each_index.select { |index| calls[index].command == "sudo" && calls[index].args.includes?("own-vm-disk") }.to_a
    reads = calls.each_index.select { |index| calls[index].command == "qemu-img" }.to_a
    reclaims.size.should eq(4)
    reads.should_not be_empty
    reclaims.max.should be < reads.min
  end

  it "still lists a running VM whose snapshot files belong to libvirt" do
    harness = LayersSpec.setup("running")
    LayersSpec.lay_out
    harness.runner.handle do |command, args, _|
      if command == "virsh" && args[2]? == "domblkinfo"
        size = args[4] == "vda" ? LayersSpec::GIB * 20 : LayersSpec::GIB * 10
        next SpecSupport::ScriptedRunner.result("Capacity:       #{size}\nAllocation:     1\nPhysical:       1\n")
      end
      next unless command == "qemu-img" && args.last.ends_with?(LayersSpec::SNAP)
      SpecSupport::ScriptedRunner.result("", "qemu-img: Could not open '#{args.last}': Permission denied", 1)
    end
    source = harness.host.move_source("web01")
    source.format.should eq("qcow2")
    source.virtual_bytes.should eq(LayersSpec::GIB * 20)
    source.files.select(&.top).map(&.virtual_bytes).should eq([LayersSpec::GIB * 20, LayersSpec::GIB * 10])
    source.files.map(&.backing).should eq([nil, "web01.qcow2", nil, "web01_data.qcow2"])
    harness.runner.calls.any? { |call| call.command == "sudo" }.should be_false
  end

  it "refuses snapshots Hot Dish didn't make" do
    harness = LayersSpec.setup
    LayersSpec.lay_out
    harness.runner.handle do |command, args, _|
      next unless command == "virsh" && args[2]? == "snapshot-list"
      SpecSupport::ScriptedRunner.result("before-upgrade\n#{LayersSpec::SNAP}\n")
    end
    expect_raises(Hotdish::Host::Error, /snapshots Hot Dish didn't make \(before-upgrade\)/) { harness.host.move_source("web01") }
  end

  it "hands every file back to hotdish before sending, and sends nothing when that fails" do
    harness = LayersSpec.setup
    LayersSpec.lay_out
    keys = Hotdish::HostTypes::MoveKeys.new("ca", "cert", "key", "peer")
    request = Hotdish::HostTypes::MoveSend.new("web01", "disk", "token", keys, [] of String, 8042, nil, 1, 1, LayersSpec.files)
    expect_raises(Exception) { harness.host.move_send(request, harness.reporter) }
    owned = harness.runner.calls.select { |call| call.command == "sudo" }.map(&.args.last)
    owned.sort.should eq(LayersSpec.layers.sort)
    harness.runner.handle do |command, _, _|
      next unless command == "sudo"
      SpecSupport::ScriptedRunner.result("", "hotdish-helper: web01.qcow2 is open in another process", 1)
    end
    expect_raises(Hotdish::Host::Error, /couldn't hand it back to hotdish: web01.qcow2 is open in another process/) { harness.host.move_send(request, harness.reporter) }
  end

  it "won't send a file that isn't one of the VM's disks" do
    harness = LayersSpec.setup
    LayersSpec.lay_out
    keys = Hotdish::HostTypes::MoveKeys.new("ca", "cert", "key", "peer")
    stray = Hotdish::HostTypes::MoveFile.new("web02.qcow2", Hotdish::Paths.disk("web02"), 1_i64, 1_i64, "qcow2", "vda")
    request = Hotdish::HostTypes::MoveSend.new("web01", "disk", "token", keys, ["127.0.0.1"], 8042, nil, 1, 1, [stray])
    expect_raises(Hotdish::Host::Error, /web02.qcow2 isn't a file name web01's disks can have/) { harness.host.move_send(request, harness.reporter) }
    harness.runner.calls.any? { |call| call.command == "sudo" }.should be_false
  end

  it "refuses to receive over a disk file that's already there" do
    harness = LayersSpec.setup
    harness.runner.handle do |command, args, _|
      next unless command == "virsh" && args[2]? == "dominfo"
      SpecSupport::ScriptedRunner.result("", "error: failed to get domain 'web01'", 1)
    end
    Dir.mkdir_p(Hotdish::Paths.disks)
    File.write(LayersSpec.data, "someone else's")
    keys = Hotdish::HostTypes::MoveKeys.new("ca", "cert", "key", "peer")
    files = LayersSpec.layers.map { |path| Hotdish::HostTypes::MoveFile.new(File.basename(path), path, 1_i64, 1_i64, "qcow2", "vda") }
    request = Hotdish::HostTypes::MoveReceive.new("web01", "disk", "token", keys, 8042, 1, 4_i64, files)
    expect_raises(Hotdish::Host::Error, /already has #{LayersSpec.data}/) { harness.host.move_receive(request, harness.reporter) }
    File.read(LayersSpec.data).should eq("someone else's")
  end

  it "puts every layer in place, defines the VM with every disk and sets its snapshots up again" do
    harness = LayersSpec.setup
    LayersSpec.absent(harness)
    LayersSpec.stage
    files = LayersSpec.files.map { |file| file.copy_with(bytes: File.size(file.path + Hotdish::LocalHost::MOVE_STAGED).to_i64) }
    harness.runner.handle do |command, args, _|
      next unless command == "virt-customize"
      target = args[args.index("-a").not_nil! + 1]
      File.exists?(LayersSpec.base).should be_true
      target.should eq("#{LayersSpec.base}.#{LayersSpec::SNAP}#{Hotdish::LocalHost::MOVE_STAGED}")
      SpecSupport::ScriptedRunner.result
    end
    harness.host.move_place(LayersSpec.place_request(files)).should eq("a0916f9c-947b-4d33-92ca-299ca7b9e78b")
    LayersSpec.layers.each do |path|
      File.exists?(path).should be_true
      File.exists?(path + Hotdish::LocalHost::MOVE_STAGED).should be_false
    end
    define = harness.runner.calls.find { |call| call.command == "virsh" && call.args[2]? == "define" }.not_nil!
    xml = XML.parse(define.input.not_nil!)
    disks = xml.xpath_nodes("/domain/devices/disk").map { |disk| {disk.xpath_node("target").not_nil!["dev"], disk.xpath_node("source").not_nil!["file"], disk.xpath_node("serial").try(&.content)} }
    disks.should eq([{"vda", "#{LayersSpec.base}.#{LayersSpec::SNAP}", nil}, {"vdb", "#{LayersSpec.data}.#{LayersSpec::SNAP}", "data"}])
    redefine = harness.runner.calls.find { |call| call.command == "virsh" && call.args[2]? == "snapshot-create" }.not_nil!
    redefine.args.should contain("--redefine")
    redefine.args.should contain("--current")
    snapshot = redefine.input.not_nil!
    snapshot.should contain("<name>#{LayersSpec::SNAP}</name>")
    snapshot.should contain("<creationTime>1796130000</creationTime>")
    snapshot.should_not contain("inactiveDomain")
    snapshot.should_not contain("/usr/bin/qemu-system-x86_64")
    snapshot.should contain("<serial>data</serial>")
    harness.runner.calls.index { |call| call.args[2]? == "define" }.not_nil!.should be < harness.runner.calls.index { |call| call.args[2]? == "snapshot-create" }.not_nil!
  end

  it "puts the files back to staged and undefines the VM when its snapshots can't be set up" do
    harness = LayersSpec.setup
    LayersSpec.absent(harness)
    LayersSpec.stage
    files = LayersSpec.files.map { |file| file.copy_with(bytes: File.size(file.path + Hotdish::LocalHost::MOVE_STAGED).to_i64) }
    harness.runner.handle do |command, args, _|
      next unless command == "virsh" && args[2]? == "snapshot-create"
      SpecSupport::ScriptedRunner.result("", "error: unsupported configuration: something libvirt didn't like", 1)
    end
    expect_raises(Hotdish::Host::Error, /something libvirt didn't like/) { harness.host.move_place(LayersSpec.place_request(files)) }
    harness.runner.calls.any? { |call| call.command == "virsh" && call.args[2]? == "undefine" }.should be_true
    LayersSpec.layers.each do |path|
      File.exists?(path).should be_false
      File.exists?(path + Hotdish::LocalHost::MOVE_STAGED).should be_true
    end
    harness.host.move_discard("web01", false, files.map(&.name))
    LayersSpec.layers.each { |path| File.exists?(path + Hotdish::LocalHost::MOVE_STAGED).should be_false }
  end

  it "refuses a layer that doesn't sit on the one below it" do
    harness = LayersSpec.setup
    LayersSpec.absent(harness)
    LayersSpec.stage
    files = LayersSpec.files.map { |file| file.copy_with(bytes: File.size(file.path + Hotdish::LocalHost::MOVE_STAGED).to_i64) }
    files[3] = files[3].copy_with(backing: "web01.qcow2")
    expect_raises(Hotdish::Host::Error, /should sit on web01_data.qcow2/) { harness.host.move_place(LayersSpec.place_request(files)) }
    harness.runner.calls.any? { |call| call.args[2]? == "define" }.should be_false
  end

  it "removes every listed file when the new copy is thrown away" do
    harness = LayersSpec.setup
    LayersSpec.lay_out
    names = LayersSpec.layers.map { |path| File.basename(path) }
    File.write(LayersSpec.layers.first + Hotdish::LocalHost::MOVE_STAGED, "staged")
    harness.host.move_discard("web01", false, names)
    File.exists?(LayersSpec.layers.first + Hotdish::LocalHost::MOVE_STAGED).should be_false
    LayersSpec.layers.each { |path| File.exists?(path).should be_true }
    harness.host.move_discard("web01", true, names)
    LayersSpec.layers.each { |path| File.exists?(path).should be_false }
    expect_raises(Hotdish::Host::Error, /isn't a file name web01's disks can have/) { harness.host.move_discard("web01", true, ["../etc/passwd"]) }
  end
end

describe Hotdish::LocalHost::MoveSnapshotXml do
  it "swaps in the new definition and points the layers at this server's disks folder" do
    Hotdish::Paths.root = SpecSupport.tmpdir
    old = LayersSpec.snapshot_xml.gsub(Hotdish::Paths.disks, "/srv/other/disks")
    snapshot = Hotdish::HostTypes::MoveSnapshot.new(LayersSpec::SNAP, old)
    files = Set{"web01.qcow2.#{LayersSpec::SNAP}", "web01_data.qcow2.#{LayersSpec::SNAP}"}
    result = Hotdish::LocalHost::MoveSnapshotXml.prepare(snapshot, "<?xml version=\"1.0\"?>\n<domain type='kvm'><name>web01</name><uuid>a0916f9c-947b-4d33-92ca-299ca7b9e78b</uuid></domain>", files)
    document = XML.parse(result)
    document.xpath_nodes("/domainsnapshot/domain").size.should eq(1)
    document.xpath_nodes("/domainsnapshot/inactiveDomain").should be_empty
    document.xpath_nodes("/domainsnapshot/disks/disk/source").map(&.["file"]).should eq(["#{Hotdish::Paths.disks}/web01.qcow2.#{LayersSpec::SNAP}", "#{Hotdish::Paths.disks}/web01_data.qcow2.#{LayersSpec::SNAP}"])
    expect_raises(Hotdish::Host::Error, /wasn't copied/) { Hotdish::LocalHost::MoveSnapshotXml.prepare(snapshot, "<domain/>", Set{"web01.qcow2.#{LayersSpec::SNAP}"}) }
    expect_raises(Hotdish::Host::Error, /isn't a snapshot name/) { Hotdish::LocalHost::MoveSnapshotXml.prepare(Hotdish::HostTypes::MoveSnapshot.new("mine", old), "<domain/>", files) }
  end
end
