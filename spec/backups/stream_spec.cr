require "../spec_helper"
require "../../src/hotdish/backups/local_pipeline"
require "../../src/hotdish/backups/service"
require "../../src/hotdish/backups/recovery"
require "./support/fake_s3"
require "./support/runner"
require "./support/tools"
require "./support/stubs"

module StreamSpec
  TOOLS    = {"zstd", "qemu-img", "qemu-io", "qemu-nbd"}.all? { |name| BackupSpecSupport.which(name) }
  VM_XML   = SpecSupport.fixture("backups/domain_live.xml")
  CAPACITY = 64_i64 * 1024 * 1024
  KB_FREE  = 76_468_256_i64

  class Rig
    property free_kb : Int64 = KB_FREE
    property used : Int64? = nil
    property refuse_pull = false
    property job_active = true
    getter disk : String
    getter modes = [] of String
    getter checkpoints = [] of String
    getter runner = ScriptedRunner.new
    @server : Process? = nil
    @root : String

    def initialize
      BackupSpecSupport.use_paths
      @root = File.tempname("hds", nil, dir: "/tmp")
      Dir.mkdir(@root)
      Hotdish::Paths.root = @root
      FileUtils.mkdir_p(Hotdish::Paths.host_dirs)
      FileUtils.mkdir_p(Hotdish::Paths.controller_dirs)
      BackupSpecSupport.use_fake_age
      Hotdish::Backups::Tools.poll_interval = 10.milliseconds
      BackupSpecSupport.mark_alerts
      @disk = File.join(@root, "vm.qcow2")
      sh("qemu-img", "create", "-q", "-f", "qcow2", @disk, CAPACITY.to_s)
      io("write -P 0x41 0 3M", "write -P 0x42 40M 1M")
      script
      Hotdish::Shell.runner = @runner
    end

    def io(*commands : String) : Nil
      sh("qemu-io", *{"-f", "qcow2"}, *commands.map { |command| "-c#{command}" }, @disk)
    end

    def sh(*args : String) : Nil
      error = IO::Memory.new
      status = Process.run(args[0], args.to_a[1..], output: Process::Redirect::Close, error: error)
      raise "#{args.join(" ")} failed: #{error}" unless status.success?
    end

    def stop_server : Nil
      @server.try do |server|
        server.terminate
        server.wait
      end
      @server = nil
    end

    def close : Nil
      stop_server
      FileUtils.rm_rf(@root)
    end

    private def script : Nil
      @runner.passthrough("qemu-img")
      @runner.on("setfacl")
      @runner.handle("df") { |_| {"Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/vda1 103081248 21312512 #{@free_kb} 22% /x\n", 0} }
      @runner.handle("du") { |args| (size = @used) ? {args[2..].map { |path| "#{size}\t#{path}\n" }.join, 0} : {"", 1} }
      @runner.on("virsh", ["dumpxml"], stdout: VM_XML)
      @runner.on("virsh", ["domstate"], stdout: "running\n")
      @runner.on("virsh", ["domblkinfo"], stdout: "Capacity:       #{CAPACITY}\n")
      @runner.on("virsh", ["domfsfreeze"])
      @runner.on("virsh", ["domfsthaw"])
      @runner.on("sudo", ["-n", Hotdish::Paths.helper, "own-backup-copy"])
      @runner.handle("virsh", ["checkpoint-list"]) { |_| {@checkpoints.map { |name| "#{name}\n" }.join, 0} }
      @runner.on("virsh", ["checkpoint-dumpxml"], stdout: "<domaincheckpoint><disks><disk name='vda' checkpoint='bitmap' size='1048576'/></disks></domaincheckpoint>")
      @runner.handle("virsh", ["checkpoint-delete"]) { |args| @checkpoints.delete(args[2]); {"", 0} }
      @runner.handle("virsh", ["domjobabort"]) { |_| stop_server; {"", 0} }
      @runner.handle("virsh", ["domjobinfo"]) do |args|
        name = args.includes?("--completed") ? "completed" : (@server && @job_active ? "active" : "none")
        {SpecSupport.fixture("backups/domjobinfo_#{name}.txt"), 0}
      end
      @runner.handle("virsh", ["backup-begin"]) { |args| begin_backup(args) }
    end

    private def begin_backup(args : Array(String)) : {String, Int32}
      xml = XML.parse(File.read(args[args.index!("--backupxml") + 1]))
      mode = xml.xpath_node("/domainbackup").not_nil!["mode"]
      @modes << mode
      return {"", 1} if mode == "pull" && @refuse_pull
      incremental = xml.xpath_node("//incremental")
      args.index("--checkpointxml").try { |index| @checkpoints << XML.parse(File.read(args[index + 1])).xpath_node("//name").not_nil!.content }
      if mode == "push"
        sh("qemu-img", "convert", "-O", "qcow2", @disk, xml.xpath_node("//target").not_nil!["file"])
        return {"", 0}
      end
      socket = xml.xpath_node("//server").not_nil!["socket"]
      socket.should eq(File.join(Hotdish::Paths.scratch, "nbd-libvirt-5f1c3a8e-2d7b-4c19-9a66-0e4d1b7a9c21", "s"))
      options = ["-r", "-t", "-e", "4", "-f", "qcow2", "-x", "vda", "-k", socket]
      options.concat(["-B", "backup-vda"]) if incremental
      @server = Process.new("qemu-nbd", options + [@disk])
      200.times { File.exists?(socket) ? break : sleep(20.milliseconds) }
      {"", 0}
    end
  end

  def self.with_rig(& : Rig, FakeS3 ->) : Nil
    rig = Rig.new
    fake = FakeS3.new
    begin
      yield rig, fake
    ensure
      rig.close
      fake.close
      BackupSpecSupport.restore_tools
    end
  end

  def self.prefix(n : Int32) : String
    "hotdish/web01/20261201T03#{n.to_s.rjust(2, '0')}00Z-#{n}/"
  end

  def self.backup(fake : FakeS3, n : Int32, stream : Bool = true, plan : Hotdish::HostTypes::ChainPlan? = nil, reporter : Hotdish::Jobs::MemoryReporter = Hotdish::Jobs::MemoryReporter.new) : Hotdish::Backups::Manifest
    request = Hotdish::HostTypes::BackupRequest.new("web01", prefix(n), fake.target, "age1recipient", {} of String => String, plan, stream)
    Hotdish::Backups::Manifest.parse(Hotdish::Backups::LocalPipeline.backup(request, reporter).manifest)
  end

  def self.fetch(fake : FakeS3, n : Int32, into : String) : String
    identity = File.join(File.dirname(into), "identity")
    File.write(identity, "AGE-SECRET-KEY-STUB")
    Hotdish::Backups::Transfer.download_file(Hotdish::S3::Client.new(fake.target), prefix(n) + "disk.qcow2.zst.age", into, identity, Hotdish::Jobs::MemoryReporter.new)
    into
  end

  def self.same?(left : String, right : String) : Bool
    Process.run("qemu-img", ["compare", "-q", "-f", "qcow2", "-F", "qcow2", left, right]).success?
  end
end

describe "streaming backups straight to the bucket" do
  it "uploads a full copy that matches the disk and leaves nothing on the host", tags: "pipeline" do
    pending!("zstd and the qemu tools are needed") unless StreamSpec::TOOLS
    StreamSpec.with_rig do |rig, fake|
      manifest = StreamSpec.backup(fake, 1)
      rig.modes.should eq(["pull"])
      rig.runner.ran?("virsh", "domjobabort", "web01").should be_true
      manifest.source_disk_virtual_size.should eq(StreamSpec::CAPACITY)
      restored = StreamSpec.fetch(fake, 1, File.join(SpecSupport.tmpdir, "disk.qcow2"))
      File.size(restored).should eq(manifest.source_disk_bytes)
      StreamSpec.same?(rig.disk, restored).should be_true
      Dir.children(Hotdish::Paths.scratch).should be_empty
    end
  end

  it "streams only what changed and rebuilds the disk from both backups", tags: "pipeline" do
    pending!("zstd and the qemu tools are needed") unless StreamSpec::TOOLS
    StreamSpec.with_rig do |rig, fake|
      first = StreamSpec.backup(fake, 1, plan: Hotdish::HostTypes::ChainPlan.new(true))
      rig.sh("qemu-img", "bitmap", "--add", "-f", "qcow2", rig.disk, "backup-vda")
      rig.io("write -P 0x43 1M 64k", "write -z 2M 1M", "write -P 0x44 50M 100k")
      parent = Hotdish::HostTypes::ChainParent.new(StreamSpec.prefix(1), first.checkpoint.not_nil!, first.source_disk_virtual_size, Time.utc.to_unix, [first.piece(StreamSpec.prefix(1))])
      second = StreamSpec.backup(fake, 2, plan: Hotdish::HostTypes::ChainPlan.new(true, parent))
      second.incremental.should be_true
      second.source_disk_bytes.should be < first.source_disk_bytes
      dir = SpecSupport.tmpdir
      base = StreamSpec.fetch(fake, 1, File.join(dir, "base.qcow2"))
      changes = StreamSpec.fetch(fake, 2, File.join(dir, "changes.qcow2"))
      StreamSpec.same?(rig.disk, base).should be_false
      Hotdish::Backups::QemuImg.stack(changes, base)
      StreamSpec.same?(rig.disk, changes).should be_true
    end
  end

  it "copies on the host when libvirt won't start a streamed backup", tags: "pipeline" do
    pending!("zstd and the qemu tools are needed") unless StreamSpec::TOOLS
    StreamSpec.with_rig do |rig, fake|
      rig.refuse_pull = true
      reporter = Hotdish::Jobs::MemoryReporter.new
      StreamSpec.backup(fake, 1, reporter: reporter)
      rig.modes.should eq(["pull", "push"])
      reporter.lines.join("\n").should contain("copying on the host first instead")
      Dir.children(Hotdish::Paths.scratch).should be_empty
    end
  end

  it "keeps nothing when libvirt ended the job before the upload finished", tags: "pipeline" do
    pending!("zstd and the qemu tools are needed") unless StreamSpec::TOOLS
    StreamSpec.with_rig do |rig, fake|
      rig.job_active = false
      expect_raises(Hotdish::Backups::Error, /ended the backup job/) { StreamSpec.backup(fake, 1) }
      fake.objects.should be_empty
      Dir.children(Hotdish::Paths.scratch).should be_empty
    end
  end
end

describe "room for a backup on the host" do
  it "goes by what the disk holds, not how big it could get", tags: "pipeline" do
    pending!("zstd and the qemu tools are needed") unless StreamSpec::TOOLS
    StreamSpec.with_rig do |rig, fake|
      huge = 500_i64 * 1024 * 1024 * 1024
      rig.runner.on("virsh", ["domblkinfo"], stdout: "Capacity:       #{huge}\n")
      expect_raises(Hotdish::Backups::CapacityError) { StreamSpec.backup(fake, 1, stream: false) }
      rig.used = 10_i64 * 1024 * 1024 * 1024
      StreamSpec.backup(fake, 2, stream: false)
      rig.modes.should eq(["push"])
    end
  end

  it "counts the space other running backups still need" do
    StreamSpec.with_rig do |_, _|
      Hotdish::Backups::ScratchSpace.claim("web01", 40_i64 * Hotdish::Backups::GIB, [] of String) { "no" }
      expect_raises(Hotdish::Backups::CapacityError, "no") { Hotdish::Backups::ScratchSpace.claim("web02", 40_i64 * Hotdish::Backups::GIB, [] of String) { "no" } }
      Hotdish::Backups::ScratchSpace.release("web01")
      Hotdish::Backups::ScratchSpace.claim("web02", 40_i64 * Hotdish::Backups::GIB, [] of String) { "no" }
      Hotdish::Backups::ScratchSpace.release("web02")
    end
  end

  it "uses the panel's figure for the VM, and asks for little when the VM streams" do
    BackupSpecSupport.reset
    host = BackupSpecSupport::StubHost.new(1_i64, "local")
    Hotdish::Hosts.register(host)
    BackupSpecSupport.configure_s3
    vm = Hotdish::VMs::Repo.find?(BackupSpecSupport.add_vm("web01")).not_nil!
    gib = Hotdish::Backups::GIB
    Hotdish::Backups::Service.scratch_needed(host, vm).should eq(gib * 20)
    Hotdish::Monitoring.store.store_host_disks(1_i64, [Hotdish::HostTypes::VmDiskUsage.new("web01", gib * 5)], Time.utc.to_unix)
    Hotdish::Backups::Service.scratch_needed(host, vm).should be < gib * 6
    Hotdish::Settings.set("backup.copy_method", "stream")
    Hotdish::Backups::Service.scratch_needed(host, vm).should eq(gib * 4)
    Hotdish::Backups::Store.save_schedule(Hotdish::Backups::Store.schedule(vm.id).copy_with(copy_method: "host"))
    Hotdish::Backups::Service.scratch_needed(host, vm).should be > gib * 5
  end
end
