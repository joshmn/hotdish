require "../spec_helper"
require "../../src/hotdish/disk_owner"

module VmDiskHelperSpec
  HELPER = File.expand_path("../../deploy/hotdish-helper", __DIR__)
  QCOW2  = Bytes[0x51, 0x46, 0x49, 0xfb, 0, 0, 0, 3]

  record Rig, host : String, disks : String, helper : String, states : String, bin : String

  def self.linux? : Bool
    File.directory?("/proc/self/fd") && Process.run("stat", ["-c", "%u", "/"]).success?
  end

  def self.rig : Rig
    host = File.join(SpecSupport.tmpdir, "host")
    disks = File.join(host, "disks")
    Dir.mkdir_p(disks)
    bin = File.join(SpecSupport.tmpdir, "bin")
    Dir.mkdir_p(bin)
    states = File.join(SpecSupport.tmpdir, "states")
    Dir.mkdir_p(states)
    File.write(File.join(bin, "virsh"), <<-SH, perm: 0o755)
      #!/bin/bash
      vm=""
      while [ "$#" -gt 0 ]; do
        [ "$1" = "--domain" ] && vm=$2
        shift
      done
      if [ -f "#{states}/$vm" ]; then
        cat "#{states}/$vm"
        exit 0
      fi
      echo "error: failed to get domain '$vm'" >&2
      exit 1
      SH
    user = `id -un`.strip
    text = File.read(HELPER)
      .sub(/^export PATH=([^\n]*)$/m, "export PATH=#{bin}:\\1")
      .sub(/^HOST_DIR=[^\n]*$/m, "HOST_DIR=#{host}")
      .sub(/^AGENT_USER=[^\n]*$/m, "AGENT_USER=#{user}")
      .sub(/^need_root\(\) \{\n[^\n]*\n\}$/m, "need_root() {\n  :\n}")
    helper = File.join(SpecSupport.tmpdir, "hotdish-helper")
    File.write(helper, text, perm: 0o755)
    Rig.new(host, disks, helper, states, bin)
  end

  def self.run(rig : Rig, *args : String) : {Int32, String}
    run_args(rig, args.to_a)
  end

  def self.run_args(rig : Rig, args : Array(String)) : {Int32, String}
    error = IO::Memory.new
    status = Process.run("bash", [rig.helper] + args, error: error, output: Process::Redirect::Close)
    {status.exit_code, error.to_s}
  end

  def self.state(rig : Rig, vm : String, text : String) : Nil
    File.write(File.join(rig.states, vm), "#{text}\n")
  end

  def self.disk(rig : Rig, name : String = "web01.qcow2", mode : Int32 = 0o644, bytes : Bytes = QCOW2) : String
    path = File.join(rig.disks, name)
    File.write(path, bytes, perm: mode)
    File.chmod(path, mode)
    path
  end
end

describe "hotdish-helper own-vm-disk" do
  it "is in the sudoers file, limited to the disks directory" do
    sudoers = File.read(File.expand_path("../../deploy/sudoers", __DIR__))
    sudoers.should contain("Cmnd_Alias HOTDISH_VM_DISK = /usr/local/lib/hotdish/hotdish-helper own-vm-disk /var/lib/hotdish/host/disks/*\n")
    sudoers.should contain("hotdish ALL=(root) NOPASSWD: HOTDISH_VM_DISK\n")
    helper = File.read(VmDiskHelperSpec::HELPER)
    helper.should contain("DISKS_DIR=\"$HOST_DIR/disks\"\n")
    helper.should contain("QEMU_USER=libvirt-qemu\n")
    helper.should contain("own-vm-disk) own_vm_disk \"$@\" ;;")
    helper.should_not match(/^\s+(own-vm-disk)[^\n]*outside_sandbox/m)
  end

  it "uses the same file names as Hot Dish's disks and snapshot overlays" do
    base = File.basename(Hotdish::Paths.disk("web01"))
    Hotdish::DiskOwner::FILE_NAME.matches?(base).should be_true
    Hotdish::DiskOwner::FILE_NAME.matches?("#{base}.hd-20261203T030405Z").should be_true
    File.read(VmDiskHelperSpec::HELPER).should contain(%q(VM_DISK_PATTERN='^([a-z][a-z0-9-]{0,62})(_[a-z][a-z0-9]{0,11})?\.qcow2(\.hd-[0-9]{8}T[0-9]{6}Z)?$'))
  end

  it "covers extra disk files and their overlays and nothing looser" do
    extra = File.basename(Hotdish::Paths.data_disk("web01", "data"))
    pattern = Regex.new(File.read(VmDiskHelperSpec::HELPER)[/^VM_DISK_PATTERN='([^']*)'$/m, 1])
    [extra, "#{extra}.hd-20261203T030405Z", "web-01_logs2.qcow2"].each do |name|
      Hotdish::DiskOwner::FILE_NAME.matches?(name).should be_true
      name.should match(pattern)
    end
    pattern.match(extra).not_nil![1].should eq("web01")
    ["web01_Data.qcow2", "web01_.qcow2", "web01_abcdefghijklm.qcow2", "web01_1x.qcow2", "web01_da-ta.qcow2", "web01_data_x.qcow2",
     "web01_data.qcow2.hd-1", "web01_data.qcow2.moving", "web01_data.qcow2.pre-restore", "web01_data.qcow2.hd-20261203T030405Z.revert", "_data.qcow2"].each do |name|
      Hotdish::DiskOwner::FILE_NAME.matches?(name).should be_false
      name.should_not match(pattern)
    end
  end

  it "hands a stopped vm's disk and overlays to the agent user without widening the mode" do
    pending!("needs linux") unless VmDiskHelperSpec.linux?
    rig = VmDiskHelperSpec.rig
    VmDiskHelperSpec.state(rig, "web01", "shut off")
    base = VmDiskHelperSpec.disk(rig, "web01.qcow2", 0o664)
    overlay = VmDiskHelperSpec.disk(rig, "web01.qcow2.hd-20261203T030405Z", 0o600)
    [base, overlay].each do |path|
      code, error = VmDiskHelperSpec.run(rig, "own-vm-disk", path)
      error.should eq("")
      code.should eq(0)
      File.info(path).owner_id.should eq(`id -u`.strip)
      File.info(path).group_id.should eq(`id -g`.strip)
    end
    File.info(base).permissions.value.should eq(0o640)
    File.info(overlay).permissions.value.should eq(0o600)
  end

  it "hands a stopped vm's extra disk and its overlay to the agent user, checking the vm's own state" do
    pending!("needs linux") unless VmDiskHelperSpec.linux?
    rig = VmDiskHelperSpec.rig
    VmDiskHelperSpec.state(rig, "web01", "shut off")
    disk = VmDiskHelperSpec.disk(rig, "web01_data.qcow2", 0o600)
    overlay = VmDiskHelperSpec.disk(rig, "web01_data.qcow2.hd-20261203T030405Z", 0o600)
    [disk, overlay].each do |path|
      code, error = VmDiskHelperSpec.run(rig, "own-vm-disk", path)
      error.should eq("")
      code.should eq(0)
    end
    VmDiskHelperSpec.state(rig, "web01", "running")
    code, error = VmDiskHelperSpec.run(rig, "own-vm-disk", disk)
    code.should eq(2)
    error.should contain("web01 is running")
  end

  it "takes a disk whose vm is gone" do
    pending!("needs linux") unless VmDiskHelperSpec.linux?
    rig = VmDiskHelperSpec.rig
    path = VmDiskHelperSpec.disk(rig, "gone.qcow2", 0o600)
    code, error = VmDiskHelperSpec.run(rig, "own-vm-disk", path)
    error.should eq("")
    code.should eq(0)
  end

  it "refuses while the vm is running, paused or libvirt can't say" do
    pending!("needs linux") unless VmDiskHelperSpec.linux?
    rig = VmDiskHelperSpec.rig
    path = VmDiskHelperSpec.disk(rig, "web01.qcow2.hd-20261203T030405Z", 0o644)
    ["running", "paused", "in shutdown"].each do |state|
      VmDiskHelperSpec.state(rig, "web01", state)
      code, error = VmDiskHelperSpec.run(rig, "own-vm-disk", path)
      code.should eq(2)
      error.should contain("web01 is #{state}, libvirt keeps its disk files until it's shut off")
    end
    File.write(File.join(rig.states, "web01"), "")
    File.write(File.join(rig.bin, "virsh"), "#!/bin/bash\necho 'error: failed to connect to the hypervisor' >&2\nexit 1\n", perm: 0o755)
    code, error = VmDiskHelperSpec.run(rig, "own-vm-disk", path)
    code.should eq(2)
    error.should contain("couldn't ask libvirt if web01 is running: error: failed to connect to the hypervisor")
    File.info(path).permissions.value.should eq(0o644)
  end

  it "refuses a file another program has open" do
    pending!("needs linux") unless VmDiskHelperSpec.linux?
    rig = VmDiskHelperSpec.rig
    VmDiskHelperSpec.state(rig, "web01", "shut off")
    path = VmDiskHelperSpec.disk(rig, "web01.qcow2", 0o644)
    holder = Process.new("bash", ["-c", "exec 3<\"$0\"; exec sleep 30", path])
    begin
      ready = false
      50.times do
        ready = Dir.glob("/proc/#{holder.pid}/fd/*").any? { |link| File.readlink(link) == path rescue false }
        break if ready
        sleep 20.milliseconds
      end
      ready.should be_true
      code, error = VmDiskHelperSpec.run(rig, "own-vm-disk", path)
      code.should eq(2)
      error.should contain("is open in process #{holder.pid}")
      File.info(path).permissions.value.should eq(0o644)
    ensure
      holder.terminate
      holder.wait
    end
  end

  it "refuses anything that isn't a hotdish disk or overlay sitting in the disks directory" do
    pending!("needs linux") unless VmDiskHelperSpec.linux?
    rig = VmDiskHelperSpec.rig
    elsewhere = File.join(rig.host, "web01.qcow2")
    File.write(elsewhere, VmDiskHelperSpec::QCOW2, perm: 0o644)
    VmDiskHelperSpec.disk(rig, "web01.qcow2.hd-20261203T030405Z.revert")
    VmDiskHelperSpec.disk(rig, "web01.qcow2.moving")
    cases = {
      "outside"     => {elsewhere, "isn't in"},
      "dot dot"     => {File.join(rig.disks, "..", "web01.qcow2"), "isn't in"},
      "relative"    => {"disks/web01.qcow2", "isn't in"},
      "nested"      => {File.join(rig.disks, "sub", "web01.qcow2"), "isn't in"},
      "revert"      => {File.join(rig.disks, "web01.qcow2.hd-20261203T030405Z.revert"), "isn't a disk or snapshot file"},
      "staged move" => {File.join(rig.disks, "web01.qcow2.moving"), "isn't a disk or snapshot file"},
      "other name"  => {File.join(rig.disks, "Web01.qcow2"), "isn't a disk or snapshot file"},
      "raw"         => {File.join(rig.disks, "web01.img"), "isn't a disk or snapshot file"},
      "odd suffix"  => {File.join(rig.disks, "web01.qcow2.hd-1"), "isn't a disk or snapshot file"},
      "bad extra"   => {File.join(rig.disks, "web01_Data.qcow2"), "isn't a disk or snapshot file"},
      "extra stage" => {File.join(rig.disks, "web01_data.qcow2.pre-restore"), "isn't a disk or snapshot file"},
      "missing"     => {File.join(rig.disks, "web02.qcow2"), "isn't a plain file"},
    }
    cases.each do |label, (path, message)|
      code, error = VmDiskHelperSpec.run(rig, "own-vm-disk", path)
      fail "#{label}: exited #{code}" unless code == 2
      fail "#{label}: #{error}" unless error.includes?(message)
    end
    File.info(elsewhere).permissions.value.should eq(0o644)
  end

  it "refuses a file that isn't a qcow2 image" do
    pending!("needs linux") unless VmDiskHelperSpec.linux?
    rig = VmDiskHelperSpec.rig
    path = VmDiskHelperSpec.disk(rig, "web01.qcow2", 0o644, "root:x:0:0\n".to_slice)
    code, error = VmDiskHelperSpec.run(rig, "own-vm-disk", path)
    code.should eq(2)
    error.should contain("isn't a qcow2 image")
    File.info(path).permissions.value.should eq(0o644)
  end

  it "refuses links and directories even with a good name" do
    pending!("needs linux") unless VmDiskHelperSpec.linux?
    rig = VmDiskHelperSpec.rig
    target = File.join(rig.host, "elsewhere.qcow2")
    File.write(target, VmDiskHelperSpec::QCOW2, perm: 0o644)
    symlink = File.join(rig.disks, "web01.qcow2")
    File.symlink(target, symlink)
    code, error = VmDiskHelperSpec.run(rig, "own-vm-disk", symlink)
    code.should eq(2)
    error.should contain("isn't a plain file")

    hardlink = File.join(rig.disks, "web02.qcow2")
    File.link(target, hardlink)
    code, error = VmDiskHelperSpec.run(rig, "own-vm-disk", hardlink)
    code.should eq(2)
    error.should contain("isn't a plain file with one link")
    File.info(target).permissions.value.should eq(0o644)

    directory = File.join(rig.disks, "web03.qcow2")
    Dir.mkdir(directory)
    code, error = VmDiskHelperSpec.run(rig, "own-vm-disk", directory)
    code.should eq(2)
    error.should contain("isn't a plain file")
  end

  it "refuses when the disks directory has been swapped for a link" do
    pending!("needs linux") unless VmDiskHelperSpec.linux?
    rig = VmDiskHelperSpec.rig
    real = File.join(rig.host, "real-disks")
    Dir.mkdir(real)
    Dir.delete(rig.disks)
    File.symlink(real, rig.disks)
    path = File.join(real, "web01.qcow2")
    File.write(path, VmDiskHelperSpec::QCOW2, perm: 0o644)
    code, error = VmDiskHelperSpec.run(rig, "own-vm-disk", File.join(rig.disks, "web01.qcow2"))
    code.should eq(2)
    error.should contain("isn't a directory owned by")
    File.info(path).permissions.value.should eq(0o644)
  end

  it "wants exactly one path" do
    pending!("needs linux") unless VmDiskHelperSpec.linux?
    rig = VmDiskHelperSpec.rig
    path = VmDiskHelperSpec.disk(rig)
    [[] of String, [path, path]].each do |extra|
      code, error = VmDiskHelperSpec.run_args(rig, ["own-vm-disk"] + extra)
      code.should eq(2)
      error.should contain("usage")
    end
    File.info(path).permissions.value.should eq(0o644)
  end
end

describe Hotdish::DiskOwner do
  it "lists only a vm's own disks, extra disks and snapshot overlays" do
    Hotdish::Paths.root = SpecSupport.tmpdir
    Dir.mkdir_p(Hotdish::Paths.disks)
    names = ["web01.qcow2", "web01.qcow2.hd-20261203T030405Z", "web01.qcow2.hd-20261203T040506Z", "web01.qcow2.hd-20261203T030405Z.revert", "web01.qcow2.moving", "web01.qcow2.pre-restore", "web012.qcow2", "web01-db.qcow2",
             "web01_data.qcow2", "web01_data.qcow2.hd-20261203T030405Z", "web01_data.qcow2.restoring", "web01_Data.qcow2", "web012_data.qcow2", "web01-db_data.qcow2"]
    names.each { |name| File.write(File.join(Hotdish::Paths.disks, name), "") }
    Hotdish::DiskOwner.files("web01").map { |path| File.basename(path) }.should eq(["web01.qcow2", "web01.qcow2.hd-20261203T030405Z", "web01.qcow2.hd-20261203T040506Z", "web01_data.qcow2", "web01_data.qcow2.hd-20261203T030405Z"])
    Hotdish::DiskOwner.files("web01-db").map { |path| File.basename(path) }.should eq(["web01-db.qcow2", "web01-db_data.qcow2"])
    Hotdish::DiskOwner.files("ghost").should be_empty
  end
end
