require "../spec_helper"
require "./vm_disk_helper_spec"

private class TakeRig
  getter rig : VmDiskHelperSpec::Rig
  getter images : String
  getter source : String

  def initialize(state : String = "shut off", header : Bytes = TakeRig.header)
    @rig = VmDiskHelperSpec.rig
    @images = File.join(File.realpath(SpecSupport.tmpdir), "images")
    Dir.mkdir_p(@images)
    @source = File.join(@images, "old name.qcow2")
    File.write(@source, header, perm: 0o664)
    File.chmod(@source, 0o664)
    vm("web01", target, state)
  end

  def self.header(backing : UInt8 = 0_u8, features : UInt8 = 0_u8) : Bytes
    bytes = Bytes.new(104)
    VmDiskHelperSpec::QCOW2.copy_to(bytes)
    bytes[15] = backing
    bytes[79] = features
    bytes
  end

  def target : String
    File.join(@rig.disks, "web01.qcow2")
  end

  def vm(name : String, disk : String, state : String = "shut off") : Nil
    VmDiskHelperSpec.state(@rig, name, state)
    File.write(File.join(@rig.states, "#{name}.disks"), " file   disk    vda   #{disk}\n file   cdrom   sda   -\n")
    File.write(File.join(@rig.bin, "virsh"), <<-SH, perm: 0o755)
      #!/bin/bash
      vm=""
      what=""
      while [ "$#" -gt 0 ]; do
        case "$1" in
          --domain) vm=$2; shift ;;
          domstate | domblklist | list) what=$1 ;;
        esac
        shift
      done
      case "$what" in
        list) for file in "#{@rig.states}"/*.disks; do basename "$file" .disks; done ;;
        domblklist) cat "#{@rig.states}/$vm.disks" ;;
        *) cat "#{@rig.states}/$vm" ;;
      esac
      SH
  end

  def take(source : String = @source, file : String = "web01.qcow2", vm : String = "web01") : {Int32, String}
    VmDiskHelperSpec.run(@rig, "take-vm-disk", vm, source, file)
  end

  def refuses(message : String, source : String = @source, file : String = "web01.qcow2") : Nil
    code, error = take(source, file)
    error.should contain(message)
    code.should eq(2)
    File.exists?(@source).should be_true
    File.info(@source).permissions.value.should eq(0o664)
  end
end

describe "hotdish-helper take-vm-disk" do
  it "is in the sudoers file and runs outside the service's sandbox" do
    sudoers = File.read(File.expand_path("../../deploy/sudoers", __DIR__))
    sudoers.should contain("hotdish ALL=(root) NOPASSWD: HOTDISH_TAKE_DISK\n")
    File.read(VmDiskHelperSpec::HELPER).should match(/^    take-vm-disk [^\n]*outside_sandbox/m)
  end

  it "moves the same file into the disks folder and hands it to the agent user" do
    pending!("needs linux") unless VmDiskHelperSpec.linux?
    rig = TakeRig.new
    before = `stat -c %i '#{rig.source}'`
    code, error = rig.take
    error.should eq("")
    code.should eq(0)
    File.exists?(rig.source).should be_false
    `stat -c %i '#{rig.target}'`.should eq(before)
    File.info(rig.target).permissions.value.should eq(0o640)
    File.info(rig.target).owner_id.should eq(`id -u`.strip)
  end

  it "lets the agent's group read a disk only its owner could" do
    pending!("needs linux") unless VmDiskHelperSpec.linux?
    rig = TakeRig.new
    File.chmod(rig.source, 0o600)
    rig.take.should eq({0, ""})
    File.info(rig.target).permissions.value.should eq(0o640)
  end

  it "refuses unless the vm is off, uses the new path and nobody else uses the old one" do
    pending!("needs linux") unless VmDiskHelperSpec.linux?
    TakeRig.new("running").refuses("web01 is running")
    rig = TakeRig.new
    rig.vm("web01", rig.source)
    rig.refuses("isn't set up to use")
    rig.vm("web01", rig.target)
    rig.vm("db01", rig.source)
    rig.refuses("db01 uses")
  end

  it "never overwrites a disk that's already there" do
    pending!("needs linux") unless VmDiskHelperSpec.linux?
    rig = TakeRig.new
    File.write(rig.target, "someone's data")
    rig.refuses("already exists")
    File.read(rig.target).should eq("someone's data")
  end

  it "refuses images that depend on another file, and things that aren't images" do
    pending!("needs linux") unless VmDiskHelperSpec.linux?
    TakeRig.new(header: TakeRig.header(backing: 1_u8)).refuses("built on top of another image")
    TakeRig.new(header: TakeRig.header(features: 4_u8)).refuses("keeps its data in another file")
    TakeRig.new(header: "root:x:0:0\n".to_slice).refuses("isn't a qcow2 image")
  end

  it "refuses links, odd paths and odd names" do
    pending!("needs linux") unless VmDiskHelperSpec.linux?
    rig = TakeRig.new
    link = File.join(rig.images, "link.qcow2")
    File.symlink(rig.source, link)
    rig.refuses("isn't a plain path", source: link)
    rig.refuses("isn't a plain path", source: File.join(rig.images, "..", "images", "old name.qcow2"))
    rig.refuses("isn't a disk name", file: "db01.qcow2")
    rig.refuses("isn't a disk name", file: "../web01.qcow2")
    File.link(rig.source, File.join(rig.images, "second.qcow2"))
    rig.refuses("one link")
  end

  it "refuses a file another program has open" do
    pending!("needs linux") unless VmDiskHelperSpec.linux?
    rig = TakeRig.new
    holder = Process.new("bash", ["-c", "exec 3<\"$0\"; exec sleep 30", rig.source])
    begin
      50.times do
        break if Dir.glob("/proc/#{holder.pid}/fd/*").any? { |entry| File.readlink(entry) == rig.source rescue false }
        sleep 20.milliseconds
      end
      rig.refuses("is open in process #{holder.pid}")
    ensure
      holder.terminate
      holder.wait
    end
  end
end

describe "hotdish-helper outside-vm-disk" do
  it "is in the sudoers file and runs outside the service's sandbox" do
    File.read(File.expand_path("../../deploy/sudoers", __DIR__)).should contain("hotdish ALL=(root) NOPASSWD: HOTDISH_OUTSIDE_DISK\n")
    File.read(VmDiskHelperSpec::HELPER).should match(/^    [^\n]*\| outside-vm-disk [^\n]*outside_sandbox/m)
  end

  it "hands a closed disk to the agent user and deletes it only once the vm lets go" do
    pending!("needs linux") unless VmDiskHelperSpec.linux?
    rig = TakeRig.new
    rig.vm("web01", rig.source)
    code, error = VmDiskHelperSpec.run(rig.rig, "outside-vm-disk", "own", "web01", rig.source)
    error.should eq("")
    code.should eq(0)
    File.info(rig.source).permissions.value.should eq(0o640)
    code, error = VmDiskHelperSpec.run(rig.rig, "outside-vm-disk", "delete", "web01", rig.source)
    code.should eq(2)
    error.should contain("web01 still uses")
    rig.vm("web01", "/elsewhere.qcow2")
    sibling = File.join(rig.images, "sibling.qcow2")
    File.write(sibling, "keep")
    code, error = VmDiskHelperSpec.run(rig.rig, "outside-vm-disk", "delete", "web01", rig.source)
    error.should eq("")
    code.should eq(0)
    File.exists?(rig.source).should be_false
    File.exists?(sibling).should be_true
  end

  it "refuses another vm's disk, an open disk, links and files that aren't disks" do
    pending!("needs linux") unless VmDiskHelperSpec.linux?
    rig = TakeRig.new
    refuse = ->(path : String, message : String) do
      {"own", "delete"}.each do |action|
        code, error = VmDiskHelperSpec.run(rig.rig, "outside-vm-disk", action, "web01", path)
        error.should contain(message)
        code.should eq(2)
      end
      File.exists?(rig.source).should be_true
    end
    rig.vm("db01", rig.source)
    refuse.call(rig.source, "db01 uses")
    rig.vm("db01", "/elsewhere.qcow2")
    text = File.join(rig.images, "notes.qcow2")
    File.write(text, "not a disk")
    refuse.call(text, "isn't a qcow2 image")
    link = File.join(rig.images, "link.qcow2")
    File.symlink(rig.source, link)
    refuse.call(link, "isn't a plain path")
    holder = Process.new("bash", ["-c", "exec 3<\"$0\"; exec sleep 30", rig.source])
    begin
      50.times do
        break if Dir.glob("/proc/#{holder.pid}/fd/*").any? { |entry| File.readlink(entry) == rig.source rescue false }
        sleep 20.milliseconds
      end
      refuse.call(rig.source, "is open in process")
    ensure
      holder.terminate
      holder.wait
    end
  end
end
