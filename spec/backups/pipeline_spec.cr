require "../spec_helper"
require "../../src/hotdish/backups/local_pipeline"
require "./support/fake_s3"
require "./support/runner"
require "./support/tools"

HAVE_TOOLS = BackupSpecSupport.which("zstd") && BackupSpecSupport.which("qemu-img")
VM_XML     = SpecSupport.fixture("backups/domain_live.xml")

private def build_runner(job_states : Array(String) = ["Unbounded", "None"]) : ScriptedRunner
  runner = ScriptedRunner.new
  runner.passthrough("qemu-img", "df")
  runner.on("virsh", ["dumpxml"], stdout: VM_XML)
  runner.on("virsh", ["domstate"], stdout: "running\n")
  runner.on("virsh", ["domblkinfo"], stdout: "Capacity:       33554432\nAllocation:     1000\nPhysical:       2000\n")
  runner.on("virsh", ["domfsfreeze"], stdout: "Froze 2 filesystem(s)\n")
  runner.on("virsh", ["domfsthaw"], stdout: "Thawed 2 filesystem(s)\n")
  runner.on("virsh", ["domjobabort"])
  runner.on("virsh", ["qemu-agent-command"], stdout: %({"return":{}}\n))
  runner.on("virsh", ["dominfo"], exit_code: 1)
  remaining = job_states.dup
  runner.handle("virsh", ["domjobinfo"]) do |args|
    if args.includes?("--completed")
      {SpecSupport.fixture("backups/domjobinfo_completed.txt"), 0}
    else
      state = remaining.size > 1 ? remaining.shift : remaining.first
      {state == "None" ? SpecSupport.fixture("backups/domjobinfo_none.txt") : SpecSupport.fixture("backups/domjobinfo_active.txt"), 0}
    end
  end
  runner.handle("virsh", ["backup-begin"]) do |args|
    xml = XML.parse(File.read(args[args.index("--backupxml").not_nil! + 1]))
    file = xml.xpath_node("//target").not_nil!["file"]
    BackupSpecSupport.write_into_qcow2(file)
    {"Backup started\n", 0}
  end
  runner
end

private def request(fake : FakeS3, prefix : String = "hotdish/web01/20261201T030405Z/") : Hotdish::HostTypes::BackupRequest
  Hotdish::HostTypes::BackupRequest.new("web01", prefix, fake.target, "age1recipient", {"ip" => "10.0.0.5", "image" => "ubuntu-22.04"})
end

private def restore_request(fake : FakeS3, mode : Hotdish::HostTypes::RestoreMode, target : String, network : Hotdish::HostTypes::NetworkSpec? = nil, identity : String = "AGE-SECRET-KEY-STUB") : Hotdish::HostTypes::RestoreRequest
  Hotdish::HostTypes::RestoreRequest.new(mode, "web01", target, "hotdish/web01/20261201T030405Z/", fake.target, identity, network, 2, 2048_i64, "ubuntu22.04", "kvm")
end

private def network : Hotdish::HostTypes::NetworkSpec
  Hotdish::HostTypes::NetworkSpec.new("br0", "52:54:00:aa:bb:cc", "192.168.10.77", 24, "192.168.10.1", ["1.1.1.1", "9.9.9.9"])
end

private def prepare(runner : ScriptedRunner = build_runner) : ScriptedRunner
  BackupSpecSupport.use_paths
  BackupSpecSupport.use_fake_age
  Hotdish::Backups::Tools.poll_interval = 10.milliseconds
  Hotdish::Backups::Tools.ping_interval = 10.milliseconds
  Hotdish::Shell.runner = runner
  runner
end

private def backup_into(fake : FakeS3, reporter : Hotdish::Jobs::MemoryReporter = Hotdish::Jobs::MemoryReporter.new) : Hotdish::HostTypes::BackupResult
  Hotdish::Backups::LocalPipeline.backup(request(fake), reporter)
end

describe Hotdish::Backups::LocalPipeline do
  after_each { BackupSpecSupport.restore_tools }

  describe "backup" do
    it "freezes, copies, uploads encrypted data and writes the manifest last", tags: "pipeline" do
      pending!("zstd and qemu-img are needed") unless HAVE_TOOLS
      fake = FakeS3.new
      runner = prepare
      reporter = Hotdish::Jobs::MemoryReporter.new
      result = backup_into(fake, reporter)

      result.object_prefix.should eq("hotdish/web01/20261201T030405Z/")
      fake.objects.keys.sort.should eq(["hotdish/web01/20261201T030405Z/disk.qcow2.zst.age", "hotdish/web01/20261201T030405Z/domain.xml", "hotdish/web01/20261201T030405Z/manifest.json"])
      disk = fake.objects["hotdish/web01/20261201T030405Z/disk.qcow2.zst.age"]
      result.size_bytes.should eq(disk.size)
      result.sha256.should eq(Digest::SHA256.hexdigest(disk))
      manifest = JSON.parse(result.manifest)
      manifest["sha256"].as_s.should eq(result.sha256)
      manifest["ip"].as_s.should eq("10.0.0.5")
      manifest["source_disk_virtual_size"].as_i64.should eq(2000384)
      String.new(fake.objects["hotdish/web01/20261201T030405Z/manifest.json"]).should eq(result.manifest)
      fake.objects["hotdish/web01/20261201T030405Z/domain.xml"].should eq(VM_XML.to_slice)

      runner.ran?("virsh", "domfsfreeze", "web01").should be_true
      runner.ran?("virsh", "backup-begin", "web01").should be_true
      runner.ran?("virsh", "domfsthaw", "web01").should be_true
      names = runner.calls.select { |call| call.command == "virsh" }.map(&.args.first)
      names.index("domfsthaw").not_nil!.should be > names.index("backup-begin").not_nil!
      Dir.children(Hotdish::Paths.scratch).should be_empty
      reporter.updates.any? { |update| update.phase == "copy" && update.percent }.should be_true
      uploads = reporter.updates.select { |update| update.phase == "upload" }
      uploads.last.percent.should eq(100.0)
      fake.close
    end

    it "continues without a freeze when the guest agent is dead", tags: "pipeline" do
      pending!("zstd and qemu-img are needed") unless HAVE_TOOLS
      fake = FakeS3.new
      runner = prepare
      runner.on("virsh", ["domfsfreeze"], stderr: "agent not responding", exit_code: 1)
      reporter = Hotdish::Jobs::MemoryReporter.new
      backup_into(fake, reporter)
      runner.ran?("virsh", "domfsthaw").should be_false
      reporter.lines.any?(&.includes?("crash consistent")).should be_true
      fake.objects.has_key?("hotdish/web01/20261201T030405Z/manifest.json").should be_true
      fake.close
    end

    it "thaws even when backup-begin fails and leaves nothing behind", tags: "pipeline" do
      fake = FakeS3.new
      runner = prepare
      runner.on("virsh", ["backup-begin"], stderr: "cannot start", exit_code: 1)
      expect_raises(Hotdish::Shell::Error, /cannot start/) { backup_into(fake) }
      runner.ran?("virsh", "domfsthaw", "web01").should be_true
      fake.objects.should be_empty
      Dir.children(Hotdish::Paths.scratch).should be_empty
      fake.close
    end

    it "blocks when scratch is smaller than the disk" do
      fake = FakeS3.new
      runner = prepare
      runner.on("virsh", ["domblkinfo"], stdout: "Capacity:       #{1_i64 << 60}\n")
      expect_raises(Hotdish::Backups::CapacityError, /scratch space/) { backup_into(fake) }
      runner.ran?("virsh", "domfsfreeze").should be_false
      fake.close
    end

    it "aborts the libvirt job and cleans up when cancelled during the copy", tags: "pipeline" do
      pending!("zstd and qemu-img are needed") unless HAVE_TOOLS
      fake = FakeS3.new
      reporter = Hotdish::Jobs::MemoryReporter.new
      runner = prepare(build_runner(["Unbounded"]))
      polled = 0
      runner.handle("virsh", ["domjobinfo"]) do |args|
        polled += 1
        reporter.cancelled = true if polled == 1
        {polled == 1 ? SpecSupport.fixture("backups/domjobinfo_active.txt") : "Job type: None\n", 0}
      end
      expect_raises(Hotdish::Jobs::Cancelled) { backup_into(fake, reporter) }
      runner.ran?("virsh", "domjobabort", "web01").should be_true
      runner.ran?("virsh", "domfsthaw", "web01").should be_true
      fake.objects.should be_empty
      Dir.children(Hotdish::Paths.scratch).should be_empty
      fake.close
    end

    it "kills the pipe and aborts when cancelled during compression", tags: "pipeline" do
      pending!("zstd and qemu-img are needed") unless HAVE_TOOLS
      fake = FakeS3.new
      reporter = Hotdish::Jobs::MemoryReporter.new
      prepare
      slow = BackupSpecSupport.install_tool(SpecSupport.tmpdir, "age", BackupSpecSupport::SLOW_AGE)
      Hotdish::Backups::Tools.age = slow
      spawn do
        sleep 600.milliseconds
        reporter.cancelled = true
      end
      started = Time.monotonic
      expect_raises(Hotdish::Jobs::Cancelled) { backup_into(fake, reporter) }
      (Time.monotonic - started).should be < 10.seconds
      fake.objects.should be_empty
      Dir.children(Hotdish::Paths.scratch).should be_empty
      fake.close
    end

    it "fails and deletes partial objects when encryption fails", tags: "pipeline" do
      pending!("zstd and qemu-img are needed") unless HAVE_TOOLS
      fake = FakeS3.new
      prepare
      bad = Hotdish::HostTypes::BackupRequest.new("web01", "hotdish/web01/20261201T030405Z/", fake.target, "bad", {} of String => String)
      expect_raises(Hotdish::Backups::Error, /age failed.*bad recipient/) { Hotdish::Backups::LocalPipeline.backup(bad, Hotdish::Jobs::MemoryReporter.new) }
      fake.objects.should be_empty
      fake.close
    end

    it "refuses prefixes that do not look like a backup" do
      fake = FakeS3.new
      prepare
      bad = Hotdish::HostTypes::BackupRequest.new("web01", "hotdish/", fake.target, "age1", {} of String => String)
      expect_raises(Hotdish::Backups::Error, /isn't a valid backup prefix, not backing up/) { Hotdish::Backups::LocalPipeline.backup(bad, Hotdish::Jobs::MemoryReporter.new) }
      fake.close
    end

    it "copies a stopped vm directly", tags: "pipeline" do
      pending!("zstd and qemu-img are needed") unless HAVE_TOOLS
      fake = FakeS3.new
      runner = prepare
      runner.on("virsh", ["domstate"], stdout: "shut off\n")
      source = File.join(Hotdish::Paths.disks, "web01.qcow2")
      BackupSpecSupport.write_into_qcow2(source)
      xml = VM_XML.gsub("/var/lib/hotdish/host/disks/web01.qcow2", source)
      runner.on("virsh", ["dumpxml"], stdout: xml)
      backup_into(fake)
      runner.ran?("virsh", "backup-begin").should be_false
      runner.ran?("virsh", "domfsfreeze").should be_false
      fake.objects.has_key?("hotdish/web01/20261201T030405Z/manifest.json").should be_true
      fake.close
    end
  end

  describe "restore" do
    it "restores as a new vm with identity reset and a rewritten domain", tags: "pipeline" do
      pending!("zstd and qemu-img are needed") unless HAVE_TOOLS
      fake = FakeS3.new
      runner = prepare
      runner.on("sudo", [] of String)
      defined_xml = ""
      runner.handle("virsh", ["define"]) do |args|
        defined_xml = File.read(args[1])
        {"Domain defined\n", 0}
      end
      runner.on("virsh", ["start"])
      runner.on("virsh", ["autostart"])
      backup_into(fake)
      reporter = Hotdish::Jobs::MemoryReporter.new
      Hotdish::Backups::LocalPipeline.restore(restore_request(fake, Hotdish::HostTypes::RestoreMode::AsNew, "web02", network), reporter)

      disk = Hotdish::Paths.disk("web02")
      File.exists?(disk).should be_true
      File.exists?(disk + ".restoring").should be_false
      Dir.children(Hotdish::Paths.scratch).should be_empty
      helper = runner.calls.find { |call| call.command == "sudo" }.not_nil!
      helper.args[0, 3].should eq(["-n", Hotdish::Paths.helper, "reset-identity"])
      helper.args[3].should eq(disk)
      doc = XML.parse(defined_xml)
      doc.xpath_string("string(/domain/name)").should eq("web02")
      doc.xpath_node("/domain/uuid").should be_nil
      doc.xpath_node("//interface/mac").not_nil!["address"].should eq("52:54:00:aa:bb:cc")
      doc.xpath_node("//interface/filterref/parameter").not_nil!["value"].should eq("192.168.10.77")
      doc.xpath_node("//disk/source").not_nil!["file"].should eq(disk)
      runner.ran?("virsh", "start", "web02").should be_true
      runner.ran?("virsh", "autostart", "web02").should be_true
      Process.run("qemu-img", ["check", disk], output: Process::Redirect::Close).success?.should be_true
      fake.close
    end

    it "writes the identity file privately and removes it afterwards", tags: "pipeline" do
      pending!("zstd and qemu-img are needed") unless HAVE_TOOLS
      fake = FakeS3.new
      runner = prepare
      runner.on("virsh", ["define"])
      runner.on("virsh", ["start"])
      runner.on("virsh", ["autostart"])
      runner.on("sudo", [] of String)
      backup_into(fake)
      Hotdish::Backups::LocalPipeline.restore(restore_request(fake, Hotdish::HostTypes::RestoreMode::AsNew, "web02", network, "AGE-SECRET-KEY-OTHER"), Hotdish::Jobs::MemoryReporter.new)
      Dir.children(Hotdish::Paths.scratch).none?(&.starts_with?("identity-")).should be_true
      fake.close
    end

    it "rejects a bad identity, leaves nothing and undefines the half made vm", tags: "pipeline" do
      pending!("zstd and qemu-img are needed") unless HAVE_TOOLS
      fake = FakeS3.new
      runner = prepare
      backup_into(fake)
      expect_raises(Hotdish::Backups::Error, /age failed.*no identity/) do
        Hotdish::Backups::LocalPipeline.restore(restore_request(fake, Hotdish::HostTypes::RestoreMode::AsNew, "web02", network, "garbage"), Hotdish::Jobs::MemoryReporter.new)
      end
      File.exists?(Hotdish::Paths.disk("web02")).should be_false
      File.exists?(Hotdish::Paths.disk("web02") + ".restoring").should be_false
      Dir.children(Hotdish::Paths.scratch).should be_empty
      fake.close
    end

    it "catches a tampered object by checksum", tags: "pipeline" do
      pending!("zstd and qemu-img are needed") unless HAVE_TOOLS
      fake = FakeS3.new
      runner = prepare
      backup_into(fake)
      key = "hotdish/web01/20261201T030405Z/disk.qcow2.zst.age"
      tampered = fake.objects[key].dup
      tampered[tampered.size // 2] = tampered[tampered.size // 2] ^ 0xff_u8
      fake.objects[key] = tampered
      expect_raises(Hotdish::Backups::Error) do
        Hotdish::Backups::LocalPipeline.restore(restore_request(fake, Hotdish::HostTypes::RestoreMode::AsNew, "web02", network), Hotdish::Jobs::MemoryReporter.new)
      end
      File.exists?(Hotdish::Paths.disk("web02")).should be_false
      fake.close
    end

    it "refuses a backup with no manifest" do
      fake = FakeS3.new
      prepare
      expect_raises(Hotdish::Backups::NotFound, /never finished/) do
        Hotdish::Backups::LocalPipeline.restore(restore_request(fake, Hotdish::HostTypes::RestoreMode::AsNew, "web02", network), Hotdish::Jobs::MemoryReporter.new)
      end
      fake.close
    end

    it "swaps the disk in place and removes the old one once the agent answers", tags: "pipeline" do
      pending!("zstd and qemu-img are needed") unless HAVE_TOOLS
      fake = FakeS3.new
      runner = prepare
      runner.on("virsh", ["start"])
      backup_into(fake)
      disk = Hotdish::Paths.disk("web01")
      File.write(disk, "old disk")
      runner.handle("virsh", ["domstate"]) { |_| {runner.ran?("virsh", "start") ? "running\n" : "shut off\n", 0} }
      runner.on("virsh", ["dumpxml"], stdout: VM_XML.gsub("/var/lib/hotdish/host/disks/web01.qcow2", disk))
      Hotdish::Backups::LocalPipeline.restore(restore_request(fake, Hotdish::HostTypes::RestoreMode::InPlace, "web01"), Hotdish::Jobs::MemoryReporter.new)
      File.read(disk).should_not eq("old disk")
      File.exists?(disk + ".pre-restore").should be_false
      runner.ran?("virsh", "start", "web01").should be_true
      fake.close
    end

    it "puts the old disk back when the restored one will not start", tags: "pipeline" do
      pending!("zstd and qemu-img are needed") unless HAVE_TOOLS
      fake = FakeS3.new
      runner = prepare
      backup_into(fake)
      disk = Hotdish::Paths.disk("web01")
      File.write(disk, "old disk")
      runner.handle("virsh", ["domstate"]) { |_| {runner.ran?("virsh", "start") ? "running\n" : "shut off\n", 0} }
      runner.on("virsh", ["dumpxml"], stdout: VM_XML.gsub("/var/lib/hotdish/host/disks/web01.qcow2", disk))
      runner.on("virsh", ["start"], stderr: "boom", exit_code: 1)
      expect_raises(Hotdish::Shell::Error, /boom/) do
        Hotdish::Backups::LocalPipeline.restore(restore_request(fake, Hotdish::HostTypes::RestoreMode::InPlace, "web01"), Hotdish::Jobs::MemoryReporter.new)
      end
      File.read(disk).should eq("old disk")
      fake.close
    end

    it "runs a drill on the isolated network and always removes the drill vm", tags: "pipeline" do
      pending!("zstd and qemu-img are needed") unless HAVE_TOOLS
      fake = FakeS3.new
      runner = prepare
      backup_into(fake)
      defined_xml = ""
      runner.handle("virsh", ["define"]) do |args|
        defined_xml = File.read(args[1])
        {"", 0}
      end
      runner.on("virsh", ["start"])
      runner.on("virsh", ["net-info"], exit_code: 1)
      runner.on("virsh", ["net-define"])
      runner.on("virsh", ["net-start"])
      runner.on("virsh", ["net-autostart"])
      runner.on("virsh", ["destroy"])
      runner.on("virsh", ["undefine"])
      Hotdish::Backups::LocalPipeline.restore(restore_request(fake, Hotdish::HostTypes::RestoreMode::Drill, "drill-web01-20261201"), Hotdish::Jobs::MemoryReporter.new)
      runner.ran?("virsh", "net-define").should be_true
      runner.ran?("virsh", "net-start", "hotdish-drill").should be_true
      runner.calls.none? { |call| call.command == "sudo" }.should be_true
      runner.ran?("virsh", "autostart").should be_false
      XML.parse(defined_xml).xpath_node("//interface/source").not_nil!["network"].should eq("hotdish-drill")
      runner.ran?("virsh", "destroy", "drill-web01-20261201").should be_true
      runner.ran?("virsh", "undefine", "drill-web01-20261201", "--nvram").should be_true
      File.exists?(Hotdish::Paths.disk("drill-web01-20261201")).should be_false
      fake.close
    end

    it "still removes the drill vm when the agent never answers", tags: "pipeline" do
      pending!("zstd and qemu-img are needed") unless HAVE_TOOLS
      fake = FakeS3.new
      runner = prepare
      backup_into(fake)
      runner.on("virsh", ["define"])
      runner.on("virsh", ["start"])
      runner.on("virsh", ["net-info"], stdout: "Active: yes\n")
      runner.on("virsh", ["destroy"])
      runner.on("virsh", ["undefine"])
      runner.on("virsh", ["qemu-agent-command"], exit_code: 1)
      request = restore_request(fake, Hotdish::HostTypes::RestoreMode::Drill, "drill-web01-20261201")
      reporter = Hotdish::Jobs::MemoryReporter.new
      spawn do
        sleep 800.milliseconds
        reporter.cancelled = true
      end
      expect_raises(Hotdish::Jobs::Cancelled) { Hotdish::Backups::LocalPipeline.restore(request, reporter) }
      runner.ran?("virsh", "undefine", "drill-web01-20261201").should be_true
      File.exists?(Hotdish::Paths.disk("drill-web01-20261201")).should be_false
      fake.close
    end
  end

  it "uses the real age binary when present" do
    pending!("age isn't installed on this machine, only the fake age wiring was exercised") unless BackupSpecSupport.which("age") && BackupSpecSupport.which("age-keygen") && HAVE_TOOLS
    fake = FakeS3.new
    runner = prepare
    Hotdish::Backups::Tools.age = "age"
    keys = IO::Memory.new
    Process.run("age-keygen", output: keys, error: Process::Redirect::Close)
    identity = keys.to_s.lines.find(&.starts_with?("AGE-SECRET-KEY")).not_nil!
    recipient = keys.to_s[/public key: (age1\w+)/, 1]
    Hotdish::Backups::LocalPipeline.backup(Hotdish::HostTypes::BackupRequest.new("web01", "hotdish/web01/20261201T030405Z/", fake.target, recipient, {} of String => String), Hotdish::Jobs::MemoryReporter.new)
    runner.on("virsh", ["define"])
    runner.on("virsh", ["start"])
    runner.on("virsh", ["autostart"])
    runner.on("sudo", [] of String)
    Hotdish::Backups::LocalPipeline.restore(restore_request(fake, Hotdish::HostTypes::RestoreMode::AsNew, "web02", network, identity), Hotdish::Jobs::MemoryReporter.new)
    File.exists?(Hotdish::Paths.disk("web02")).should be_true
    fake.close
  end
end
