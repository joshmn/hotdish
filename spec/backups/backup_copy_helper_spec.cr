require "../spec_helper"
require "../../src/hotdish/server"

module BackupCopyHelperSpec
  HELPER = File.expand_path("../../deploy/hotdish-helper", __DIR__)

  record Rig, host : String, scratch : String, helper : String

  def self.linux? : Bool
    File.directory?("/proc/self/fd") && Process.run("stat", ["-c", "%u", "/"]).success?
  end

  def self.rig : Rig
    host = File.join(SpecSupport.tmpdir, "host")
    scratch = File.join(host, "scratch")
    Dir.mkdir_p(scratch)
    user = `id -un`.strip
    text = File.read(HELPER)
      .sub(/^HOST_DIR=[^\n]*$/m, "HOST_DIR=#{host}")
      .sub(/^AGENT_USER=[^\n]*$/m, "AGENT_USER=#{user}")
      .sub(/^need_root\(\) \{\n[^\n]*\n\}$/m, "need_root() {\n  :\n}")
    helper = File.join(SpecSupport.tmpdir, "hotdish-helper")
    File.write(helper, text, perm: 0o755)
    Rig.new(host, scratch, helper)
  end

  def self.run(rig : Rig, *args : String) : {Int32, String}
    run_args(rig, args.to_a)
  end

  def self.run_args(rig : Rig, args : Array(String)) : {Int32, String}
    error = IO::Memory.new
    status = Process.run("bash", [rig.helper] + args, error: error, output: Process::Redirect::Close)
    {status.exit_code, error.to_s}
  end

  def self.copy(rig : Rig, name : String = "web01-20261203T030405Z.qcow2", mode : Int32 = 0o644) : String
    path = File.join(rig.scratch, name)
    File.write(path, "qcow2 bytes", perm: mode)
    File.chmod(path, mode)
    path
  end
end

describe "hotdish-helper own-backup-copy" do
  it "is in the sudoers file, limited to the scratch directory" do
    sudoers = File.read(File.expand_path("../../deploy/sudoers", __DIR__))
    sudoers.should contain("Cmnd_Alias HOTDISH_BACKUP_COPY = /usr/local/lib/hotdish/hotdish-helper own-backup-copy /var/lib/hotdish/host/scratch/*\n")
    sudoers.should contain("hotdish ALL=(root) NOPASSWD: HOTDISH_BACKUP_COPY\n")
    helper = File.read(BackupCopyHelperSpec::HELPER)
    helper.should contain("HOST_DIR=/var/lib/hotdish/host\n")
    helper.should contain("SCRATCH_DIR=\"$HOST_DIR/scratch\"\n")
    helper.should contain("AGENT_USER=hotdish\n")
    helper.should contain("own-backup-copy) own_backup_copy \"$@\" ;;")
  end

  it "has the installer make scratch traversable for qemu" do
    File.read(File.expand_path("../../deploy/install.sh", __DIR__)).should contain(%(ensure_dir 0711 hotdish:hotdish "$HOST_DIR/scratch"))
  end

  it "hands a backup copy in scratch to the agent user, private" do
    pending!("needs linux") unless BackupCopyHelperSpec.linux?
    rig = BackupCopyHelperSpec.rig
    path = BackupCopyHelperSpec.copy(rig)
    code, error = BackupCopyHelperSpec.run(rig, "own-backup-copy", path)
    error.should eq("")
    code.should eq(0)
    info = File.info(path)
    info.permissions.value.should eq(0o600)
    info.owner_id.should eq(`id -u`.strip)
    info.group_id.should eq(`id -g`.strip)
    File.read(path).should eq("qcow2 bytes")
  end

  it "hands an extra disk's backup copy to the agent user too" do
    pending!("needs linux") unless BackupCopyHelperSpec.linux?
    rig = BackupCopyHelperSpec.rig
    path = BackupCopyHelperSpec.copy(rig, "web01-20261203T030405Z-data.qcow2")
    code, error = BackupCopyHelperSpec.run(rig, "own-backup-copy", path)
    error.should eq("")
    code.should eq(0)
    File.info(path).permissions.value.should eq(0o600)
  end

  it "accepts the copy names the pipeline writes and nothing looser" do
    pattern = File.read(BackupCopyHelperSpec::HELPER)[/^BACKUP_COPY_PATTERN='([^']*)'$/m, 1]
    regex = Regex.new(pattern)
    time = Time.utc(2026, 12, 3, 3, 4, 5)
    Hotdish::Paths.root = SpecSupport.tmpdir
    File.basename(Hotdish::Backups::Naming.scratch_file("web-01", time)).should match(regex)
    File.basename(Hotdish::Backups::Naming.data_disk_scratch("web-01", time, "data2")).should match(regex)
    ["web01-20261203T030405Z-Data.qcow2", "web01-20261203T030405Z-.qcow2", "web01-20261203T030405Z-abcdefghijklm.qcow2",
     "web01-20261203T030405Z-1x.qcow2", "web01-20261203T030405Z-data.qcow2.zst", "web01-20261203T030405Z-data-x.qcow2"].each do |name|
      name.should_not match(regex)
    end
  end

  it "refuses anything that isn't a backup copy sitting in scratch" do
    pending!("needs linux") unless BackupCopyHelperSpec.linux?
    rig = BackupCopyHelperSpec.rig
    elsewhere = File.join(rig.host, "web01-20261203T030405Z.qcow2")
    File.write(elsewhere, "not scratch", perm: 0o644)
    good = BackupCopyHelperSpec.copy(rig)
    cases = {
      "outside"      => {elsewhere, "isn't in"},
      "dot dot"      => {File.join(rig.scratch, "..", "web01-20261203T030405Z.qcow2"), "isn't in"},
      "relative"     => {"scratch/web01-20261203T030405Z.qcow2", "isn't in"},
      "nested"       => {File.join(rig.scratch, "sub", "web01-20261203T030405Z.qcow2"), "isn't in"},
      "odd name"     => {File.join(rig.scratch, "identity-0123456789abcdef"), "isn't a backup copy"},
      "domain xml"   => {File.join(rig.scratch, "web01-backup.xml"), "isn't a backup copy"},
      "no timestamp" => {File.join(rig.scratch, "web01.qcow2"), "isn't a backup copy"},
      "bad disk"     => {File.join(rig.scratch, "web01-20261203T030405Z-Data.qcow2"), "isn't a backup copy"},
      "missing"      => {File.join(rig.scratch, "web02-20261203T030405Z.qcow2"), "isn't a plain file"},
    }
    File.write(File.join(rig.scratch, "identity-0123456789abcdef"), "secret", perm: 0o644)
    cases.each do |label, (path, message)|
      code, error = BackupCopyHelperSpec.run(rig, "own-backup-copy", path)
      fail "#{label}: exited #{code}" unless code == 2
      fail "#{label}: #{error}" unless error.includes?(message)
    end
    File.info(elsewhere).permissions.value.should eq(0o644)
    File.info(File.join(rig.scratch, "identity-0123456789abcdef")).permissions.value.should eq(0o644)
    File.info(good).permissions.value.should eq(0o644)
  end

  it "refuses links and directories even with a good name" do
    pending!("needs linux") unless BackupCopyHelperSpec.linux?
    rig = BackupCopyHelperSpec.rig
    target = File.join(rig.host, "elsewhere.qcow2")
    File.write(target, "elsewhere", perm: 0o644)
    symlink = File.join(rig.scratch, "web01-20261203T030405Z.qcow2")
    File.symlink(target, symlink)
    code, error = BackupCopyHelperSpec.run(rig, "own-backup-copy", symlink)
    code.should eq(2)
    error.should contain("isn't a plain file")

    hardlink = File.join(rig.scratch, "web02-20261203T030405Z.qcow2")
    File.link(target, hardlink)
    code, error = BackupCopyHelperSpec.run(rig, "own-backup-copy", hardlink)
    code.should eq(2)
    error.should contain("isn't a plain file left by a finished backup job")
    File.info(target).permissions.value.should eq(0o644)

    directory = File.join(rig.scratch, "web03-20261203T030405Z.qcow2")
    Dir.mkdir(directory)
    code, error = BackupCopyHelperSpec.run(rig, "own-backup-copy", directory)
    code.should eq(2)
    error.should contain("isn't a plain file")
  end

  it "refuses when scratch itself has been swapped for a link" do
    pending!("needs linux") unless BackupCopyHelperSpec.linux?
    rig = BackupCopyHelperSpec.rig
    real = File.join(rig.host, "real-scratch")
    Dir.mkdir(real)
    Dir.delete(rig.scratch)
    File.symlink(real, rig.scratch)
    path = File.join(real, "web01-20261203T030405Z.qcow2")
    File.write(path, "elsewhere", perm: 0o644)
    code, error = BackupCopyHelperSpec.run(rig, "own-backup-copy", File.join(rig.scratch, "web01-20261203T030405Z.qcow2"))
    code.should eq(2)
    error.should contain("isn't a directory owned by")
    File.info(path).permissions.value.should eq(0o644)
  end

  it "wants exactly one path" do
    pending!("needs linux") unless BackupCopyHelperSpec.linux?
    rig = BackupCopyHelperSpec.rig
    path = BackupCopyHelperSpec.copy(rig)
    [[] of String, [path, path]].each do |extra|
      code, error = BackupCopyHelperSpec.run_args(rig, ["own-backup-copy"] + extra)
      code.should eq(2)
      error.should contain("usage")
    end
    File.info(path).permissions.value.should eq(0o644)
  end
end

describe "Hotdish::Server.make_directories" do
  it "keeps scratch traversable for qemu even when it already exists" do
    root = SpecSupport.tmpdir
    Hotdish::Paths.root = root
    Dir.mkdir_p(Hotdish::Paths.scratch, 0o750)
    File.chmod(Hotdish::Paths.scratch, 0o750)
    Hotdish::Server.make_directories(Hotdish::Role::Agent)
    File.info(Hotdish::Paths.scratch).permissions.value.should eq(0o711)
    File.info(Hotdish::Paths.disks).permissions.value.should eq(0o711)
  end
end
