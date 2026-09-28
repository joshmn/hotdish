require "../spec_helper"
require "../../src/hotdish/backups/local_pipeline"
require "./support/fake_s3"
require "./support/runner"
require "./support/tools"
require "./support/stubs"

HAVE_TOOLS = BackupSpecSupport.which("zstd") && BackupSpecSupport.which("qemu-img")
VM_XML     = SpecSupport.fixture("backups/domain_live.xml")
DF_LINUX   = "Filesystem     1024-blocks      Used Available Capacity Mounted on\n/dev/vda1        103081248  21312512  76468256      22% /var/lib/hotdish\n"

private def build_runner(job_states : Array(String) = ["Unbounded", "None"]) : ScriptedRunner
  runner = ScriptedRunner.new
  runner.passthrough("qemu-img")
  runner.on("df", stdout: DF_LINUX)
  runner.on("virsh", ["dumpxml"], stdout: VM_XML)
  runner.on("virsh", ["domstate"], stdout: "running\n")
  runner.on("virsh", ["domblkinfo"], stdout: "Capacity:       33554432\nAllocation:     1000\nPhysical:       2000\n")
  runner.on("virsh", ["domfsfreeze"], stdout: "Froze 2 filesystem(s)\n")
  runner.on("virsh", ["domfsthaw"], stdout: "Thawed 2 filesystem(s)\n")
  runner.on("virsh", ["domjobabort"])
  runner.on("virsh", ["qemu-agent-command"], stdout: %({"return":{}}\n))
  runner.on("virsh", ["dominfo"], exit_code: 1)
  runner.on("sudo", ["-n", Hotdish::Paths.helper, "own-backup-copy"])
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

private def request(fake : FakeS3, prefix : String = "hotdish/web01/20261201T030405Z-7/") : Hotdish::HostTypes::BackupRequest
  Hotdish::HostTypes::BackupRequest.new("web01", prefix, fake.target, "age1recipient", {"ip" => "10.0.0.5", "image" => "ubuntu-24.04"})
end

module PanelRecord
  class_property sha256 : String = ""
  class_property size_bytes : Int64 = 0_i64
  class_property virtual_size : Int64 = 0_i64
  class_property source_bytes : Int64 = 0_i64

  def self.reset : Nil
    @@sha256 = ""
    @@size_bytes = 0_i64
    @@virtual_size = 0_i64
    @@source_bytes = 0_i64
  end

  def self.record(result : Hotdish::HostTypes::BackupResult) : Nil
    manifest = JSON.parse(result.manifest)
    @@sha256 = result.sha256
    @@size_bytes = result.size_bytes
    @@virtual_size = manifest["source_disk_virtual_size"].as_i64
    @@source_bytes = manifest["source_disk_bytes"].as_i64
  end
end

private def restore_request(fake : FakeS3, mode : Hotdish::HostTypes::RestoreMode, target : String, network : Hotdish::HostTypes::NetworkSpec? = nil, identity : String = "AGE-SECRET-KEY-STUB", sha256 : String = PanelRecord.sha256, size_bytes : Int64 = PanelRecord.size_bytes) : Hotdish::HostTypes::RestoreRequest
  Hotdish::HostTypes::RestoreRequest.new(mode, "web01", target, "hotdish/web01/20261201T030405Z-7/", fake.target, identity, network, 2, 2048_i64, "ubuntu24.04", "kvm", sha256, size_bytes, PanelRecord.virtual_size, PanelRecord.source_bytes)
end

private def network : Hotdish::HostTypes::NetworkSpec
  Hotdish::HostTypes::NetworkSpec.new("br0", "52:54:00:aa:bb:cc", "192.168.10.77", 24, "192.168.10.1", ["1.1.1.1", "9.9.9.9"])
end

private def prepare(runner : ScriptedRunner = build_runner) : ScriptedRunner
  BackupSpecSupport.use_paths
  BackupSpecSupport.use_fake_age
  Hotdish::Backups::Tools.poll_interval = 10.milliseconds
  Hotdish::Backups::Tools.ping_interval = 10.milliseconds
  Hotdish::Backups::Tools.thaw_retry_delay = 0.seconds
  PanelRecord.reset
  Hotdish::Backups::Hooks.alert = ->(rule_key : String, subject : String, message : String) { Hotdish::Monitoring::Alerts.fire(rule_key, subject, message) }
  Hotdish::Monitoring::Alerts.reset
  Hotdish::Shell.runner = runner
  runner
end

private def backup_into(fake : FakeS3, reporter : Hotdish::Jobs::MemoryReporter = Hotdish::Jobs::MemoryReporter.new) : Hotdish::HostTypes::BackupResult
  result = Hotdish::Backups::LocalPipeline.backup(request(fake), reporter)
  PanelRecord.record(result)
  result
end

private def in_place_setup(fake : FakeS3, runner : ScriptedRunner) : String
  backup_into(fake)
  disk = Hotdish::Paths.disk("web01")
  File.write(disk, "old disk")
  runner.handle("virsh", ["domstate"]) { |_| {runner.ran?("virsh", "start") ? "running\n" : "shut off\n", 0} }
  runner.on("virsh", ["dumpxml"], stdout: VM_XML.gsub("/var/lib/hotdish/host/disks/web01.qcow2", disk))
  disk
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

      result.object_prefix.should eq("hotdish/web01/20261201T030405Z-7/")
      fake.objects.keys.sort.should eq(["hotdish/web01/20261201T030405Z-7/disk.qcow2.zst.age", "hotdish/web01/20261201T030405Z-7/domain.xml", "hotdish/web01/20261201T030405Z-7/manifest.json"])
      disk = fake.objects["hotdish/web01/20261201T030405Z-7/disk.qcow2.zst.age"]
      result.size_bytes.should eq(disk.size)
      result.sha256.should eq(Digest::SHA256.hexdigest(disk))
      manifest = JSON.parse(result.manifest)
      manifest["sha256"].as_s.should eq(result.sha256)
      manifest["ip"].as_s.should eq("10.0.0.5")
      manifest["source_disk_virtual_size"].as_i64.should eq(2000384)
      manifest["extra"]["vcpus"].as_s.should eq("2")
      manifest["extra"]["ram_mb"].as_s.should eq("2048")
      manifest["extra"]["disk_gb"].as_s.should eq("1")
      manifest["extra"]["osinfo"].as_s.should eq("ubuntu24.04")
      String.new(fake.objects["hotdish/web01/20261201T030405Z-7/manifest.json"]).should eq(result.manifest)
      fake.objects["hotdish/web01/20261201T030405Z-7/domain.xml"].should eq(VM_XML.to_slice)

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
      runner.on("virsh", ["domfsfreeze"], stderr: "error: Guest agent is not responding: QEMU guest agent is not connected", exit_code: 1)
      reporter = Hotdish::Jobs::MemoryReporter.new
      backup_into(fake, reporter)
      runner.ran?("virsh", "domfsthaw").should be_false
      reporter.lines.any?(&.includes?("crash consistent")).should be_true
      fake.objects.has_key?("hotdish/web01/20261201T030405Z-7/manifest.json").should be_true
      fake.close
    end

    it "still thaws after a freeze that timed out", tags: "pipeline" do
      pending!("zstd and qemu-img are needed") unless HAVE_TOOLS
      fake = FakeS3.new
      runner = prepare
      runner.on("virsh", ["domfsfreeze"], stderr: "timed out after 30s", exit_code: 124)
      backup_into(fake)
      runner.count("virsh", "domfsthaw").should eq(1)
      fake.close
    end

    it "retries the thaw three times, alerts and aborts the job when it never works" do
      fake = FakeS3.new
      runner = prepare
      runner.on("virsh", ["domfsthaw"], stderr: "agent hung", exit_code: 1)
      expect_raises(Hotdish::Backups::Error, /couldn't thaw web01/) { backup_into(fake) }
      runner.count("virsh", "domfsthaw").should eq(3)
      runner.ran?("virsh", "domjobabort", "web01").should be_true
      Hotdish::Monitoring::Alerts.fired("backup_failed").first.message.should contain("thaw")
      fake.objects.should be_empty
      fake.close
    end

    it "sends the thaw alert through the hook instead of monitoring" do
      fake = FakeS3.new
      runner = prepare
      runner.on("virsh", ["domfsthaw"], stderr: "agent hung", exit_code: 1)
      seen = [] of {String, String, String}
      Hotdish::Backups::Hooks.alert = ->(rule_key : String, subject : String, message : String) { seen << {rule_key, subject, message}; nil }
      expect_raises(Hotdish::Backups::Error, /couldn't thaw web01/) { backup_into(fake) }
      seen.size.should eq(1)
      seen.first[0].should eq("backup_failed")
      seen.first[1].should eq("vm:web01")
      seen.first[2].should contain("thaw")
      Hotdish::Monitoring::Alerts.fired("backup_failed").should be_empty
      fake.close
    end

    it "keeps what the caller says about the vm over what it works out from the domain", tags: "pipeline" do
      pending!("zstd and qemu-img are needed") unless HAVE_TOOLS
      fake = FakeS3.new
      prepare
      asked = Hotdish::HostTypes::BackupRequest.new("web01", "hotdish/web01/20261201T030405Z-7/", fake.target, "age1recipient", {"vcpus" => "8", "disk_gb" => "40"})
      manifest = JSON.parse(Hotdish::Backups::LocalPipeline.backup(asked, Hotdish::Jobs::MemoryReporter.new).manifest)
      manifest["extra"]["vcpus"].as_s.should eq("8")
      manifest["extra"]["disk_gb"].as_s.should eq("40")
      manifest["extra"]["ram_mb"].as_s.should eq("2048")
      manifest["extra"]["osinfo"].as_s.should eq("ubuntu24.04")
      fake.close
    end

    it "gives every virsh call a timeout and the long ones the right one", tags: "pipeline" do
      pending!("zstd and qemu-img are needed") unless HAVE_TOOLS
      fake = FakeS3.new
      runner = prepare
      backup_into(fake)
      virsh = runner.calls.select { |call| call.command == "virsh" }
      virsh.all? { |call| !call.timeout.nil? }.should be_true
      virsh.find { |call| call.args.first == "domfsfreeze" }.not_nil!.timeout.should eq(30.seconds)
      virsh.find { |call| call.args.first == "domfsthaw" }.not_nil!.timeout.should eq(30.seconds)
      virsh.find { |call| call.args.first == "backup-begin" }.not_nil!.timeout.should eq(60.seconds)
      fake.close
    end

    it "reports a rate while the copy runs", tags: "pipeline" do
      pending!("zstd and qemu-img are needed") unless HAVE_TOOLS
      fake = FakeS3.new
      prepare
      reporter = Hotdish::Jobs::MemoryReporter.new
      backup_into(fake, reporter)
      copies = reporter.updates.select { |update| update.phase == "copy" && update.percent }
      copies.any?(&.rate).should be_true
      copies.any?(&.eta_seconds).should be_true
      fake.close
    end

    it "fails closed when libvirt says the job never completed" do
      [
        {"none", "Job type:         None\n", 0, /didn't report the backup job as completed/},
        {"failed", "Job type:         Failed\nOperation:        Backup\n", 0, /reported that the backup job failed/},
        {"cancelled", "Job type:         Cancelled\n", 0, /cancelled the backup job/},
        {"error", "", 1, /couldn't read how the backup job/},
        {"partial", "Job type:         Completed\nOperation:        Backup\nData processed:   1.000 GiB\nData remaining:   0.000 B\nData total:       20.000 GiB\n", 0, /ended having processed/},
        {"no totals", "Job type:         Completed\nOperation:        Backup\n", 0, /ended having processed/},
      ].each do |(label, output, code, message)|
        fake = FakeS3.new
        runner = prepare(build_runner(["Unbounded", "None"]))
        runner.handle("virsh", ["domjobinfo"]) do |args|
          if args.includes?("--completed")
            {output, code}
          else
            {runner.count("virsh", "domjobinfo") > 1 ? SpecSupport.fixture("backups/domjobinfo_none.txt") : SpecSupport.fixture("backups/domjobinfo_active.txt"), 0}
          end
        end
        begin
          expect_raises(Hotdish::Backups::Error, message) { backup_into(fake) }
        rescue ex : Spec::AssertionFailed
          raise Spec::AssertionFailed.new("#{label}: #{ex.message}", ex.file, ex.line)
        end
        fake.objects.should be_empty
        Dir.children(Hotdish::Paths.scratch).should be_empty
        fake.close
      end
    end

    it "asks libvirt to keep the completed stats when reading them", tags: "pipeline" do
      pending!("zstd and qemu-img are needed") unless HAVE_TOOLS
      fake = FakeS3.new
      runner = prepare
      backup_into(fake)
      completed = runner.calls.find { |call| call.command == "virsh" && call.args.includes?("--completed") }.not_nil!
      completed.args.should contain("--keep-completed")
      fake.close
    end

    it "thaws even when backup-begin fails and leaves nothing behind", tags: "pipeline" do
      fake = FakeS3.new
      runner = prepare
      runner.on("virsh", ["backup-begin"], stderr: "cannot start", exit_code: 1)
      expect_raises(Hotdish::Backups::Virsh::BeginFailed, /cannot start/) { backup_into(fake) }
      runner.ran?("virsh", "domfsthaw", "web01").should be_true
      fake.objects.should be_empty
      Dir.children(Hotdish::Paths.scratch).should be_empty
      fake.close
    end

    it "blocks when scratch is smaller than the disk" do
      fake = FakeS3.new
      runner = prepare
      runner.on("virsh", ["domblkinfo"], stdout: "Capacity:       #{1_i64 << 60}\n")
      expect_raises(Hotdish::Backups::CapacityError, /free to copy the disks of web01 before uploading them/) { backup_into(fake) }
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
      started = Time.instant
      expect_raises(Hotdish::Jobs::Cancelled) { backup_into(fake, reporter) }
      (Time.instant - started).should be < 10.seconds
      fake.objects.should be_empty
      Dir.children(Hotdish::Paths.scratch).should be_empty
      fake.close
    end

    it "fails and deletes partial objects when encryption fails", tags: "pipeline" do
      pending!("zstd and qemu-img are needed") unless HAVE_TOOLS
      fake = FakeS3.new
      prepare
      bad = Hotdish::HostTypes::BackupRequest.new("web01", "hotdish/web01/20261201T030405Z-7/", fake.target, "bad", {} of String => String)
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

    it "has the root helper hand libvirt's copy to hotdish before reading it", tags: "pipeline" do
      pending!("zstd and qemu-img are needed") unless HAVE_TOOLS
      fake = FakeS3.new
      runner = prepare
      File.chmod(Hotdish::Paths.scratch, 0o750)
      backup_into(fake)
      helper = runner.calls.select { |call| call.command == "sudo" }
      helper.size.should eq(1)
      helper.first.args[0, 3].should eq(["-n", Hotdish::Paths.helper, "own-backup-copy"])
      helper.first.args.last.should match(/\A#{Regex.escape(Hotdish::Paths.scratch)}\/web01-\d{8}T\d{6}Z\.qcow2\z/)
      helper.first.args.size.should eq(4)
      helper.first.timeout.should eq(30.seconds)
      order = runner.calls.map { |call| {call.command, call.args} }
      took = order.index { |(command, _)| command == "sudo" }.not_nil!
      completed = order.index { |(command, args)| command == "virsh" && args.includes?("--completed") }.not_nil!
      read = order.index { |(command, args)| command == "qemu-img" && args.includes?(helper.first.args.last) }.not_nil!
      took.should be > completed
      took.should be < read
      File.info(Hotdish::Paths.scratch).permissions.value.should eq(0o711)
      fake.close
    end

    it "fails cleanly when the root helper won't hand the copy over", tags: "pipeline" do
      pending!("zstd and qemu-img are needed") unless HAVE_TOOLS
      fake = FakeS3.new
      runner = prepare
      runner.on("sudo", ["-n", Hotdish::Paths.helper, "own-backup-copy"], stderr: "sudo: a password is required\n", exit_code: 1)
      expect_raises(Hotdish::Backups::Error, /libvirt left the copy owned by root and the root helper couldn't give it to hotdish: sudo: a password is required/) { backup_into(fake) }
      runner.calls.any? { |call| call.command == "qemu-img" }.should be_false
      fake.objects.should be_empty
      Dir.children(Hotdish::Paths.scratch).should be_empty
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
      runner.calls.any? { |call| call.command == "sudo" }.should be_false
      fake.objects.has_key?("hotdish/web01/20261201T030405Z-7/manifest.json").should be_true
      fake.close
    end

    it "hands a stopped vm's disk and snapshot files back to hotdish before copying them", tags: "pipeline" do
      pending!("zstd and qemu-img are needed") unless HAVE_TOOLS
      fake = FakeS3.new
      runner = prepare
      runner.on("virsh", ["domstate"], stdout: "shut off\n")
      source = File.join(Hotdish::Paths.disks, "web01.qcow2")
      BackupSpecSupport.write_into_qcow2(source)
      overlay = "#{source}.hd-20261201T120000Z"
      File.write(overlay, "")
      File.write(File.join(Hotdish::Paths.disks, "web012.qcow2"), "")
      runner.on("virsh", ["dumpxml"], stdout: VM_XML.gsub("/var/lib/hotdish/host/disks/web01.qcow2", source))
      copies_seen = [] of Int32
      runner.handle("sudo", ["-n", Hotdish::Paths.helper, "own-vm-disk"]) do |_|
        copies_seen << Dir.children(Hotdish::Paths.scratch).count(&.ends_with?(".qcow2"))
        {"", 0}
      end
      Hotdish::DiskOwner.uid = "someone-else"
      begin
        backup_into(fake)
      ensure
        Hotdish::DiskOwner.uid = LibC.getuid.to_s
      end
      helper = runner.calls.select { |call| call.command == "sudo" }
      helper.map(&.args).should eq([["-n", Hotdish::Paths.helper, "own-vm-disk", source], ["-n", Hotdish::Paths.helper, "own-vm-disk", overlay]])
      copies_seen.should eq([0, 0])
      fake.objects.has_key?("hotdish/web01/20261201T030405Z-7/manifest.json").should be_true
      fake.close
    end

    it "fails cleanly when the helper won't hand a stopped vm's disk back", tags: "pipeline" do
      pending!("zstd and qemu-img are needed") unless HAVE_TOOLS
      fake = FakeS3.new
      runner = prepare
      runner.on("virsh", ["domstate"], stdout: "shut off\n")
      runner.on("sudo", ["-n", Hotdish::Paths.helper, "own-vm-disk"], stderr: "hotdish-helper: /var/lib/hotdish/host/disks/web01.qcow2 is open in process 4242, not touching it\n", exit_code: 2)
      source = File.join(Hotdish::Paths.disks, "web01.qcow2")
      BackupSpecSupport.write_into_qcow2(source)
      runner.on("virsh", ["dumpxml"], stdout: VM_XML.gsub("/var/lib/hotdish/host/disks/web01.qcow2", source))
      Hotdish::DiskOwner.uid = "someone-else"
      begin
        expect_raises(Hotdish::Backups::Error, /web01.qcow2 owned by another user, and the root helper couldn't hand it back to hotdish: .*is open in process 4242/) { backup_into(fake) }
      ensure
        Hotdish::DiskOwner.uid = LibC.getuid.to_s
      end
      Dir.children(Hotdish::Paths.scratch).should be_empty
      fake.objects.should be_empty
      fake.close
    end
  end

  describe "restore" do
    it "restores as a new vm with identity reset and a rewritten domain", tags: "pipeline" do
      pending!("zstd and qemu-img are needed") unless HAVE_TOOLS
      fake = FakeS3.new
      runner = prepare
      uploaded = ""
      uploaded_mode = 0
      uploaded_text = ""
      runner.handle("virt-customize", [] of String) do |args|
        uploaded = args[args.index("--upload").not_nil! + 1].split(":").first
        uploaded_mode = File.info(uploaded).permissions.value & 0o777
        uploaded_text = File.read(uploaded)
        {"", 0}
      end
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
      reset = runner.calls.find { |call| call.command == "virt-customize" }.not_nil!
      reset.timeout.should eq(10.minutes)
      reset.args.should eq([
        "--no-network", "-a", disk,
        "--delete", "/var/lib/tailscale/tailscaled.state",
        "--run-command", "rm -f /etc/ssh/ssh_host_*",
        "--truncate", "/etc/machine-id",
        "--upload", "#{uploaded}:/etc/netplan/50-hotdish.yaml",
        "--chmod", "0600:/etc/netplan/50-hotdish.yaml",
      ])
      uploaded_mode.should eq(0o600)
      uploaded_text.should contain("192.168.10.77")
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

    it "restores as a new vm through download links alone, with no keys", tags: "pipeline" do
      pending!("zstd and qemu-img are needed") unless HAVE_TOOLS
      fake = FakeS3.new
      runner = prepare
      runner.on("virt-customize", [] of String)
      runner.on("virsh", ["define"])
      runner.on("virsh", ["start"])
      runner.on("virsh", ["autostart"])
      backup_into(fake)
      before = fake.requests.size
      keyed = restore_request(fake, Hotdish::HostTypes::RestoreMode::AsNew, "web02", network)
      urls = Hotdish::S3::Presign.restore_urls(fake.target, keyed.object_prefix, Hotdish::Backups::Naming::RESTORE_OBJECTS, 6.hours)
      request = keyed.copy_with(s3: nil, urls: urls)
      request.to_json.should_not contain("secret_key")
      reporter = Hotdish::Jobs::MemoryReporter.new
      Hotdish::Backups::LocalPipeline.restore(request, reporter)
      File.exists?(Hotdish::Paths.disk("web02")).should be_true
      Process.run("qemu-img", ["check", Hotdish::Paths.disk("web02")], output: Process::Redirect::Close).success?.should be_true
      used = fake.requests[before..]
      used.size.should eq(3)
      fake.presigned.size.should eq(3)
      fake.presigned.map(&.split('/').last).sort.should eq(["disk.qcow2.zst.age", "domain.xml", "manifest.json"])
      reporter.lines.join("\n").should_not contain("X-Amz-")
      fake.close
    end

    it "removes the half made vm and says the links ran out when they expire partway", tags: "pipeline" do
      pending!("zstd and qemu-img are needed") unless HAVE_TOOLS
      fake = FakeS3.new
      runner = prepare
      runner.on("virt-customize", [] of String)
      runner.on("virsh", ["define"])
      runner.on("virsh", ["start"])
      runner.on("virsh", ["autostart"])
      runner.on("virsh", ["destroy"])
      runner.on("virsh", ["undefine"])
      backup_into(fake)
      keyed = restore_request(fake, Hotdish::HostTypes::RestoreMode::AsNew, "web02", network)
      urls = Hotdish::S3::Presign.restore_urls(fake.target, keyed.object_prefix, Hotdish::Backups::Naming::RESTORE_OBJECTS, 6.hours)
      fake.reset_get_after = 64_i64
      fake.expire_after = 2
      source_objects = fake.objects.transform_values(&.dup)
      error = expect_raises(Hotdish::S3::Expired) do
        Hotdish::Backups::LocalPipeline.restore(keyed.copy_with(s3: nil, urls: urls), Hotdish::Jobs::MemoryReporter.new)
      end
      error.message.to_s.should eq("the download links for this backup expired before the restore finished. The backup and the VM it came from weren't touched. Start the restore again")
      File.exists?(Hotdish::Paths.disk("web02")).should be_false
      File.exists?(Hotdish::Paths.disk("web02") + ".restoring").should be_false
      runner.ran?("virsh", "define").should be_false
      fake.objects.should eq(source_objects)
      fake.close
    end

    it "refuses a request that carries neither keys nor links" do
      fake = FakeS3.new
      prepare
      request = restore_request(fake, Hotdish::HostTypes::RestoreMode::AsNew, "web02", network, sha256: "0" * 64, size_bytes: 1_i64).copy_with(s3: nil)
      expect_raises(Hotdish::Backups::Error, /didn't say where to download this backup from/) do
        Hotdish::Backups::LocalPipeline.restore(request, Hotdish::Jobs::MemoryReporter.new)
      end
      fake.close
    end

    it "writes the identity file privately and removes it afterwards", tags: "pipeline" do
      pending!("zstd and qemu-img are needed") unless HAVE_TOOLS
      fake = FakeS3.new
      runner = prepare
      runner.on("virsh", ["define"])
      runner.on("virsh", ["start"])
      runner.on("virsh", ["autostart"])
      runner.on("virt-customize", [] of String)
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
      key = "hotdish/web01/20261201T030405Z-7/disk.qcow2.zst.age"
      tampered = fake.objects[key].dup
      tampered[tampered.size // 2] = tampered[tampered.size // 2] ^ 0xff_u8
      fake.objects[key] = tampered
      expect_raises(Hotdish::Backups::Error) do
        Hotdish::Backups::LocalPipeline.restore(restore_request(fake, Hotdish::HostTypes::RestoreMode::AsNew, "web02", network), Hotdish::Jobs::MemoryReporter.new)
      end
      File.exists?(Hotdish::Paths.disk("web02")).should be_false
      fake.close
    end

    it "refuses data the panel never recorded a checksum for" do
      fake = FakeS3.new
      prepare
      expect_raises(Hotdish::Backups::Error, /no recorded checksum/) do
        Hotdish::Backups::LocalPipeline.restore(restore_request(fake, Hotdish::HostTypes::RestoreMode::AsNew, "web02", network), Hotdish::Jobs::MemoryReporter.new)
      end
      fake.close
    end

    it "refuses a request carrying a zero size even with a checksum" do
      fake = FakeS3.new
      prepare
      expect_raises(Hotdish::Backups::Error, /no recorded checksum/) do
        Hotdish::Backups::LocalPipeline.restore(restore_request(fake, Hotdish::HostTypes::RestoreMode::AsNew, "web02", network, sha256: "0" * 64, size_bytes: 0_i64), Hotdish::Jobs::MemoryReporter.new)
      end
      fake.close
    end

    it "refuses a backup with no manifest" do
      fake = FakeS3.new
      prepare
      expect_raises(Hotdish::Backups::NotFound, /never finished/) do
        Hotdish::Backups::LocalPipeline.restore(restore_request(fake, Hotdish::HostTypes::RestoreMode::AsNew, "web02", network, sha256: "0" * 64, size_bytes: 1_i64), Hotdish::Jobs::MemoryReporter.new)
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
      disk = in_place_setup(fake, runner)
      starts = 0
      runner.handle("virsh", ["start"]) do |_|
        starts += 1
        starts == 1 ? {"", 1} : {"", 0}
      end
      expect_raises(Hotdish::Shell::Error) do
        Hotdish::Backups::LocalPipeline.restore(restore_request(fake, Hotdish::HostTypes::RestoreMode::InPlace, "web01"), Hotdish::Jobs::MemoryReporter.new)
      end
      File.read(disk).should eq("old disk")
      File.exists?(disk + ".pre-restore").should be_false
      starts.should eq(2)
      fake.close
    end

    it "puts the old disk back when the guest agent never answers", tags: "pipeline" do
      pending!("zstd and qemu-img are needed") unless HAVE_TOOLS
      fake = FakeS3.new
      runner = prepare
      disk = in_place_setup(fake, runner)
      runner.on("virsh", ["start"])
      runner.on("virsh", ["qemu-agent-command"], exit_code: 1)
      Hotdish::Backups::Tools.agent_timeout = 150.milliseconds
      expect_raises(Hotdish::Backups::Error, /didn't answer/) do
        Hotdish::Backups::LocalPipeline.restore(restore_request(fake, Hotdish::HostTypes::RestoreMode::InPlace, "web01"), Hotdish::Jobs::MemoryReporter.new)
      end
      File.read(disk).should eq("old disk")
      File.exists?(disk + ".pre-restore").should be_false
      runner.count("virsh", "start", "web01").should eq(2)
      runner.ran?("virsh", "destroy", "web01").should be_true
      fake.close
    end

    it "says so clearly when the rollback itself cannot start the vm", tags: "pipeline" do
      pending!("zstd and qemu-img are needed") unless HAVE_TOOLS
      fake = FakeS3.new
      runner = prepare
      disk = in_place_setup(fake, runner)
      runner.on("virsh", ["start"], stderr: "no kvm today", exit_code: 1)
      expect_raises(Hotdish::Backups::Error, /old disk is back at .* but web01 wouldn't start: no kvm today/) do
        Hotdish::Backups::LocalPipeline.restore(restore_request(fake, Hotdish::HostTypes::RestoreMode::InPlace, "web01"), Hotdish::Jobs::MemoryReporter.new)
      end
      File.read(disk).should eq("old disk")
      fake.close
    end

    it "refuses an in place restore while a .pre-restore is lying around and leaves it alone", tags: "pipeline" do
      pending!("zstd and qemu-img are needed") unless HAVE_TOOLS
      fake = FakeS3.new
      runner = prepare
      disk = in_place_setup(fake, runner)
      File.write(disk + ".pre-restore", "precious")
      expect_raises(Hotdish::Backups::Error, /left over from an earlier restore/) do
        Hotdish::Backups::LocalPipeline.restore(restore_request(fake, Hotdish::HostTypes::RestoreMode::InPlace, "web01"), Hotdish::Jobs::MemoryReporter.new)
      end
      File.read(disk + ".pre-restore").should eq("precious")
      File.read(disk).should eq("old disk")
      runner.ran?("virsh", "shutdown").should be_false
      runner.ran?("virsh", "destroy").should be_false
      fake.close
    end

    it "refuses an in place restore when the disk is missing" do
      fake = FakeS3.new
      runner = prepare
      fake.objects["hotdish/web01/20261201T030405Z-7/manifest.json"] = Bytes[1]
      gone = File.join(Hotdish::Paths.disks, "gone.qcow2")
      runner.on("virsh", ["dumpxml"], stdout: VM_XML.gsub("/var/lib/hotdish/host/disks/web01.qcow2", gone))
      expect_raises(Hotdish::Backups::Error, /is missing, so it can't be restored in place/) do
        Hotdish::Backups::LocalPipeline.restore(restore_request(fake, Hotdish::HostTypes::RestoreMode::InPlace, "web01", sha256: "0" * 64, size_bytes: 1_i64), Hotdish::Jobs::MemoryReporter.new)
      end
      runner.ran?("virsh", "shutdown").should be_false
      fake.close
    end

    it "checks the download against the panel's record, not the manifest in the bucket", tags: "pipeline" do
      pending!("zstd and qemu-img are needed") unless HAVE_TOOLS
      fake = FakeS3.new
      runner = prepare
      result = backup_into(fake)
      expect_raises(Hotdish::Backups::Error, /checksum mismatch.*panel recorded/) do
        Hotdish::Backups::LocalPipeline.restore(restore_request(fake, Hotdish::HostTypes::RestoreMode::AsNew, "web02", network, sha256: "f" * 64), Hotdish::Jobs::MemoryReporter.new)
      end
      expect_raises(Hotdish::Backups::Error, /downloaded \d+ bytes but the panel recorded/) do
        Hotdish::Backups::LocalPipeline.restore(restore_request(fake, Hotdish::HostTypes::RestoreMode::AsNew, "web02", network, size_bytes: result.size_bytes + 1), Hotdish::Jobs::MemoryReporter.new)
      end
      File.exists?(Hotdish::Paths.disk("web02")).should be_false
      runner.ran?("virsh", "define").should be_false
      fake.close
    end

    it "refuses a restored image that points at a backing file", tags: "pipeline" do
      pending!("zstd and qemu-img are needed") unless HAVE_TOOLS
      fake = FakeS3.new
      runner = prepare
      base = File.join(Hotdish::Paths.scratch, "..", "base.raw")
      File.write(base, "x" * 4096)
      runner.handle("virsh", ["backup-begin"]) do |args|
        xml = XML.parse(File.read(args[args.index("--backupxml").not_nil! + 1]))
        file = xml.xpath_node("//target").not_nil!["file"]
        Process.run("qemu-img", ["create", "-q", "-f", "qcow2", "-b", base, "-F", "raw", file], error: Process::Redirect::Close)
        {"", 0}
      end
      backup_into(fake)
      expect_raises(Hotdish::Backups::Error, /backing file/) do
        Hotdish::Backups::LocalPipeline.restore(restore_request(fake, Hotdish::HostTypes::RestoreMode::AsNew, "web02", network), Hotdish::Jobs::MemoryReporter.new)
      end
      File.exists?(Hotdish::Paths.disk("web02")).should be_false
      fake.close
    end

    it "builds the defined domain from an allowlist whatever the bucket holds", tags: "pipeline" do
      pending!("zstd and qemu-img are needed") unless HAVE_TOOLS
      fake = FakeS3.new
      runner = prepare
      backup_into(fake)
      hostile = VM_XML.sub("</devices>", "<filesystem type='mount'><source dir='/'/><target dir='root'/></filesystem><hostdev mode='subsystem' type='pci'/></devices>").sub("<os>", "<os><kernel>/etc/passwd</kernel><cmdline>init=/bin/sh</cmdline>").sub("<memory", "<memoryBacking><source type='file'/></memoryBacking><memory")
      fake.objects["hotdish/web01/20261201T030405Z-7/domain.xml"] = hostile.to_slice
      defined_xml = ""
      runner.handle("virsh", ["define"]) do |args|
        defined_xml = File.read(args[1])
        {"", 0}
      end
      runner.on("virsh", ["start"])
      runner.on("virsh", ["autostart"])
      runner.on("virt-customize", [] of String)
      Hotdish::Backups::LocalPipeline.restore(restore_request(fake, Hotdish::HostTypes::RestoreMode::AsNew, "web02", network), Hotdish::Jobs::MemoryReporter.new)
      defined_xml.should_not contain("filesystem")
      defined_xml.should_not contain("hostdev")
      defined_xml.should_not contain("kernel")
      defined_xml.should_not contain("cmdline")
      defined_xml.should_not contain("memoryBacking")
      defined_xml.should_not contain("emulator")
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
      runner.calls.none? { |call| call.command == "virt-customize" }.should be_true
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
    result = Hotdish::Backups::LocalPipeline.backup(Hotdish::HostTypes::BackupRequest.new("web01", "hotdish/web01/20261201T030405Z-7/", fake.target, recipient, {} of String => String), Hotdish::Jobs::MemoryReporter.new)
    PanelRecord.record(result)
    runner.on("virsh", ["define"])
    runner.on("virsh", ["start"])
    runner.on("virsh", ["autostart"])
    runner.on("virt-customize", [] of String)
    Hotdish::Backups::LocalPipeline.restore(restore_request(fake, Hotdish::HostTypes::RestoreMode::AsNew, "web02", network, identity), Hotdish::Jobs::MemoryReporter.new)
    File.exists?(Hotdish::Paths.disk("web02")).should be_true
    fake.close
  end
end

describe "restoring a VM whose system uses NetworkManager or is unknown" do
  it "uploads a NetworkManager keyfile instead of netplan", tags: "pipeline" do
    pending!("zstd and qemu-img are needed") unless HAVE_TOOLS
    fake = FakeS3.new
    runner = prepare
    uploaded_text = ""
    runner.handle("virt-customize", [] of String) do |args|
      uploaded_text = File.read(args[args.index("--upload").not_nil! + 1].split(":").first)
      {"", 0}
    end
    runner.on("virsh", ["define"])
    runner.on("virsh", ["start"])
    runner.on("virsh", ["autostart"])
    backup_into(fake)
    request = restore_request(fake, Hotdish::HostTypes::RestoreMode::AsNew, "web02", network).copy_with(guest_network: "networkmanager")
    Hotdish::Backups::LocalPipeline.restore(request, Hotdish::Jobs::MemoryReporter.new)
    reset = runner.calls.find { |call| call.command == "virt-customize" }.not_nil!
    target = "/etc/NetworkManager/system-connections/hotdish-main.nmconnection"
    reset.args.should contain("0600:#{target}")
    reset.args.any?(&.ends_with?(":#{target}")).should be_true
    reset.args.any?(&.includes?("/etc/netplan")).should be_false
    uploaded_text.should contain("address1=192.168.10.77/")
    uploaded_text.should contain("mac-address=")
    fake.close
  end

  it "resets identity without touching the network and skips the agent wait for an ISO install", tags: "pipeline" do
    pending!("zstd and qemu-img are needed") unless HAVE_TOOLS
    fake = FakeS3.new
    runner = prepare
    runner.on("virt-customize", [] of String)
    runner.on("virsh", ["define"])
    runner.on("virsh", ["start"])
    runner.on("virsh", ["autostart"])
    backup_into(fake)
    reporter = Hotdish::Jobs::MemoryReporter.new
    request = restore_request(fake, Hotdish::HostTypes::RestoreMode::AsNew, "web02", network).copy_with(guest_network: "none", wait_for_agent: false)
    Hotdish::Backups::LocalPipeline.restore(request, reporter)
    reset = runner.calls.find { |call| call.command == "virt-customize" }.not_nil!
    reset.args.includes?("--upload").should be_false
    reporter.lines.any?(&.includes?("so it didn't write the new address")).should be_true
    reporter.lines.any?(&.includes?("not waiting for the guest agent")).should be_true
    fake.close
  end
end
