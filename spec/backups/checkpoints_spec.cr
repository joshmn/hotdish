require "../spec_helper"
require "../../src/hotdish/backups/local_pipeline"
require "../../src/hotdish/backups/agent_scheduler"
require "./support/fake_s3"
require "./support/runner"
require "./support/tools"
require "./support/stubs"

module Hotdish::Backups::LocalPipeline
  def self.spec_fetch(client : S3::Client | S3::UrlReader, request : HostTypes::RestoreRequest, identity : String, destination : String, reporter : Jobs::Reporter) : String
    fetch_disk(client, request, identity, destination, reporter)
  end
end

module CheckpointSpec
  CHAIN_TOOLS = BackupSpecSupport.which("zstd") && BackupSpecSupport.which("qemu-img") && BackupSpecSupport.which("qemu-io")
  VM_XML      = SpecSupport.fixture("backups/domain_live.xml")
  CAPACITY    = 2000384_i64
  DF          = "Filesystem     1024-blocks      Used Available Capacity Mounted on\n/dev/vda1        103081248  21312512  76468256      22% /var/lib/hotdish\n"

  class Libvirt
    property checkpoints = [] of String
    property size_ok = true
    property refuse_incremental = false
    property refuse_checkpoints = false
    property live = true
    property xml : String = VM_XML
    getter begins = [] of {String, String?}
    getter deleted = [] of Array(String)
  end

  def self.prepare(libvirt : Libvirt) : ScriptedRunner
    BackupSpecSupport.use_paths
    BackupSpecSupport.use_fake_age
    Hotdish::Backups::Tools.poll_interval = 10.milliseconds
    Hotdish::Monitoring::Alerts.reset
    runner = ScriptedRunner.new
    runner.passthrough("qemu-img")
    runner.on("df", stdout: DF)
    runner.handle("virsh", ["dumpxml"]) { |_| {libvirt.xml, 0} }
    runner.handle("virsh", ["domstate"]) { |_| {libvirt.live ? "running\n" : "shut off\n", 0} }
    runner.on("virsh", ["domblkinfo"], stdout: "Capacity:       #{CAPACITY}\nAllocation:     1000\nPhysical:       2000\n")
    runner.on("virsh", ["domfsfreeze"], stdout: "Froze 2 filesystem(s)\n")
    runner.on("virsh", ["domfsthaw"], stdout: "Thawed 2 filesystem(s)\n")
    runner.on("virsh", ["domjobabort"])
    runner.on("sudo", ["-n", Hotdish::Paths.helper, "own-backup-copy"])
    runner.handle("virsh", ["checkpoint-list"]) { |_| {libvirt.checkpoints.map { |name| name + "\n" }.join, 0} }
    runner.handle("virsh", ["checkpoint-dumpxml"]) do |_|
      libvirt.size_ok ? {"<domaincheckpoint>\n  <disks>\n    <disk name='vda' checkpoint='bitmap' bitmap='x' size='1048576'/>\n  </disks>\n</domaincheckpoint>\n", 0} : {"", 1}
    end
    runner.handle("virsh", ["checkpoint-delete"]) do |args|
      libvirt.deleted << args
      libvirt.checkpoints.delete(args[2])
      {"", 0}
    end
    runner.handle("virsh", ["domjobinfo"]) do |args|
      {SpecSupport.fixture(args.includes?("--completed") ? "backups/domjobinfo_completed.txt" : "backups/domjobinfo_none.txt"), 0}
    end
    runner.handle("virsh", ["backup-begin"]) do |args|
      backup_xml = XML.parse(File.read(args[args.index("--backupxml").not_nil! + 1]))
      incremental = backup_xml.xpath_node("//incremental").try(&.content)
      if incremental && libvirt.refuse_incremental
        next {"error: checkpoint inconsistent: missing or broken bitmap '#{incremental}' for disk 'vda'", 1}
      end
      checkpoint = args.index("--checkpointxml").try { |index| XML.parse(File.read(args[index + 1])).xpath_node("//name").not_nil!.content }
      next {"error: unsupported configuration: checkpoints are not supported", 1} if checkpoint && libvirt.refuse_checkpoints
      libvirt.begins << {checkpoint || "", incremental}
      libvirt.checkpoints << checkpoint if checkpoint
      BackupSpecSupport.write_into_qcow2(backup_xml.xpath_node("//target").not_nil!["file"])
      {"Backup started\n", 0}
    end
    Hotdish::Shell.runner = runner
    runner
  end

  def self.prefix(n : Int32) : String
    "hotdish/web01/20261201T03#{n.to_s.rjust(2, '0')}00Z-#{n}/"
  end

  def self.backup(fake : FakeS3, n : Int32, plan : Hotdish::HostTypes::ChainPlan?, reporter : Hotdish::Jobs::MemoryReporter = Hotdish::Jobs::MemoryReporter.new) : Hotdish::Backups::Manifest
    request = Hotdish::HostTypes::BackupRequest.new("web01", prefix(n), fake.target, "age1recipient", {} of String => String, plan)
    Hotdish::Backups::Manifest.parse(Hotdish::Backups::LocalPipeline.backup(request, reporter).manifest)
  end

  def self.parent(manifest : Hotdish::Backups::Manifest, n : Int32, earlier : Array(Hotdish::HostTypes::ChainPiece) = [] of Hotdish::HostTypes::ChainPiece) : Hotdish::HostTypes::ChainParent
    Hotdish::HostTypes::ChainParent.new(prefix(n), manifest.checkpoint.not_nil!, manifest.source_disk_virtual_size, Time.utc.to_unix, earlier + [manifest.piece(prefix(n))])
  end

  def self.sh(command : String, args : Array(String)) : Nil
    status = Process.run(command, args, error: Process::Redirect::Close, output: Process::Redirect::Close)
    raise "#{command} #{args.join(" ")} failed" unless status.success?
  end

  def self.same?(left : String, right : String) : Bool
    Process.run("qemu-img", ["compare", "-q", "-f", "qcow2", "-F", "qcow2", left, right]).success?
  end
end

describe Hotdish::Backups::Checkpoints do
  describe "taking backups" do
    it "takes a full backup with a checkpoint, then an incremental that builds on it", tags: "pipeline" do
      pending!("zstd and qemu-img are needed") unless CheckpointSpec::CHAIN_TOOLS
      libvirt = CheckpointSpec::Libvirt.new
      runner = CheckpointSpec.prepare(libvirt)
      fake = FakeS3.new
      first = CheckpointSpec.backup(fake, 1, Hotdish::HostTypes::ChainPlan.new(true))
      first.full?.should be_true
      first.checkpoint.should eq("hotdish-20261201T030100Z-1")
      libvirt.begins.should eq([{"hotdish-20261201T030100Z-1", nil}])
      state = Hotdish::Backups::Checkpoints.load("web01").not_nil!
      state.checkpoint.should eq("hotdish-20261201T030100Z-1")
      state.pieces.map(&.object_prefix).should eq([CheckpointSpec.prefix(1)])
      state.disk_path.should eq("/var/lib/hotdish/host/disks/web01.qcow2")

      reporter = Hotdish::Jobs::MemoryReporter.new
      runner.calls.clear
      second = CheckpointSpec.backup(fake, 2, Hotdish::HostTypes::ChainPlan.new(true, CheckpointSpec.parent(first, 1)), reporter)
      second.incremental.should be_true
      second.version.should eq(2)
      took = runner.calls.index { |call| call.command == "sudo" && call.args[0, 3] == ["-n", Hotdish::Paths.helper, "own-backup-copy"] }.not_nil!
      detached = runner.calls.index { |call| call.command == "qemu-img" && call.args.first == "rebase" }.not_nil!
      took.should be < detached
      runner.calls[took].args.last.should eq(runner.calls[detached].args.last)
      second.parent.should eq(CheckpointSpec.prefix(1))
      second.parent_checkpoint.should eq("hotdish-20261201T030100Z-1")
      second.chain.should eq([first.piece(CheckpointSpec.prefix(1))])
      libvirt.begins.last.should eq({"hotdish-20261201T030200Z-2", "hotdish-20261201T030100Z-1"})
      libvirt.checkpoints.should eq(["hotdish-20261201T030200Z-2"])
      libvirt.deleted.map { |args| args[2] }.should contain("hotdish-20261201T030100Z-1")
      reporter.lines.join("\n").should contain("only what changed since")
      after = Hotdish::Backups::Checkpoints.load("web01").not_nil!
      after.checkpoint.should eq("hotdish-20261201T030200Z-2")
      after.pieces.size.should eq(2)
      fake.objects.has_key?(CheckpointSpec.prefix(2) + "disk.qcow2.zst.age").should be_true
      Dir.children(Hotdish::Paths.scratch).should be_empty
      fake.close
    end

    it "accepts an incremental with nothing to copy when libvirt reports no byte counts", tags: "pipeline" do
      pending!("zstd and qemu-img are needed") unless CheckpointSpec::CHAIN_TOOLS
      libvirt = CheckpointSpec::Libvirt.new
      runner = CheckpointSpec.prepare(libvirt)
      fake = FakeS3.new
      first = CheckpointSpec.backup(fake, 1, Hotdish::HostTypes::ChainPlan.new(true))
      runner.handle("virsh", ["domjobinfo"]) do |args|
        args.includes?("--completed") ? {"Job type:         Completed\nOperation:        Backup\n", 0} : {SpecSupport.fixture("backups/domjobinfo_none.txt"), 0}
      end
      second = CheckpointSpec.backup(fake, 2, Hotdish::HostTypes::ChainPlan.new(true, CheckpointSpec.parent(first, 1)))
      second.incremental.should be_true
      fake.close
    end

    it "falls back to a full backup for every reason the checkpoint can't be trusted", tags: "pipeline" do
      pending!("zstd and qemu-img are needed") unless CheckpointSpec::CHAIN_TOOLS
      cases = {
        "no record"  => ->(libvirt : CheckpointSpec::Libvirt) { Hotdish::Backups::Checkpoints.forget("web01"); "no record of the last backup's checkpoint" },
        "list"       => ->(libvirt : CheckpointSpec::Libvirt) { libvirt.checkpoints << "hotdish-20261201T050000Z-9"; "checkpoints don't match" },
        "bitmap"     => ->(libvirt : CheckpointSpec::Libvirt) { libvirt.size_ok = false; "change tracking" },
        "resize"     => ->(libvirt : CheckpointSpec::Libvirt) { state = Hotdish::Backups::Checkpoints.load("web01").not_nil!; Hotdish::Backups::Checkpoints.save(state.copy_with(virtual_size: 1_i64)); "disk size changed" },
        "disk moved" => ->(libvirt : CheckpointSpec::Libvirt) { state = Hotdish::Backups::Checkpoints.load("web01").not_nil!; Hotdish::Backups::Checkpoints.save(state.copy_with(disk_path: "/elsewhere.qcow2")); "disk file changed" },
        "snapshots"  => ->(libvirt : CheckpointSpec::Libvirt) { libvirt.xml = CheckpointSpec::VM_XML.sub("<backingStore/>", "<backingStore type='file'><format type='qcow2'/><source file='/var/lib/hotdish/host/disks/web01.qcow2.base'/></backingStore>"); "has snapshots" },
        "off"        => ->(libvirt : CheckpointSpec::Libvirt) do
          disk = Hotdish::Paths.disk("web01")
          BackupSpecSupport.write_into_qcow2(disk)
          libvirt.xml = CheckpointSpec::VM_XML.gsub("/var/lib/hotdish/host/disks/web01.qcow2", disk)
          libvirt.live = false
          "the VM is off"
        end,
        "missing parent" => ->(libvirt : CheckpointSpec::Libvirt) { "MISSING" },
      }
      cases.each do |label, breaker|
        libvirt = CheckpointSpec::Libvirt.new
        CheckpointSpec.prepare(libvirt)
        fake = FakeS3.new
        first = CheckpointSpec.backup(fake, 1, Hotdish::HostTypes::ChainPlan.new(true))
        expected = breaker.call(libvirt)
        if expected == "MISSING"
          fake.objects.delete(CheckpointSpec.prefix(1) + "disk.qcow2.zst.age")
          expected = "isn't complete in the bucket"
        end
        reporter = Hotdish::Jobs::MemoryReporter.new
        second = CheckpointSpec.backup(fake, 2, Hotdish::HostTypes::ChainPlan.new(true, CheckpointSpec.parent(first, 1)), reporter)
        second.full?.should be_true
        second.chain.should be_empty
        log = reporter.lines.join("\n")
        fail "#{label}: expected #{expected.inspect} in #{log}" unless log.includes?(expected)
        if label.in?("snapshots", "off")
          second.checkpoint.should be_nil
          Hotdish::Backups::Checkpoints.load("web01").should be_nil
        else
          second.checkpoint.should eq("hotdish-20261201T030200Z-2")
          libvirt.checkpoints.should eq(["hotdish-20261201T030200Z-2"])
        end
        fake.close
      end
    end

    it "takes a full backup in the same job when libvirt refuses the incremental", tags: "pipeline" do
      pending!("zstd and qemu-img are needed") unless CheckpointSpec::CHAIN_TOOLS
      libvirt = CheckpointSpec::Libvirt.new
      CheckpointSpec.prepare(libvirt)
      fake = FakeS3.new
      first = CheckpointSpec.backup(fake, 1, Hotdish::HostTypes::ChainPlan.new(true))
      libvirt.refuse_incremental = true
      reporter = Hotdish::Jobs::MemoryReporter.new
      second = CheckpointSpec.backup(fake, 2, Hotdish::HostTypes::ChainPlan.new(true, CheckpointSpec.parent(first, 1)), reporter)
      second.full?.should be_true
      second.checkpoint.should eq("hotdish-20261201T030200Z-2")
      reporter.lines.join("\n").should contain("couldn't start a changes-only backup")
      libvirt.deleted.map { |args| args[2] }.should contain("hotdish-20261201T030100Z-1")
      fake.close
    end

    it "still takes the full backup when libvirt won't make a checkpoint at all", tags: "pipeline" do
      pending!("zstd and qemu-img are needed") unless CheckpointSpec::CHAIN_TOOLS
      libvirt = CheckpointSpec::Libvirt.new
      CheckpointSpec.prepare(libvirt)
      libvirt.refuse_checkpoints = true
      fake = FakeS3.new
      reporter = Hotdish::Jobs::MemoryReporter.new
      manifest = CheckpointSpec.backup(fake, 1, Hotdish::HostTypes::ChainPlan.new(true), reporter)
      manifest.full?.should be_true
      manifest.checkpoint.should be_nil
      reporter.lines.join("\n").should contain("taking a full backup with no checkpoint")
      Hotdish::Backups::Checkpoints.load("web01").should be_nil
      fake.close
    end

    it "drops every checkpoint when the copy fails, so the next backup is full" do
      libvirt = CheckpointSpec::Libvirt.new
      runner = CheckpointSpec.prepare(libvirt)
      libvirt.checkpoints << "hotdish-20261201T030100Z-1"
      runner.handle("virsh", ["domjobinfo"]) do |args|
        {SpecSupport.fixture(args.includes?("--completed") ? "backups/domjobinfo_failed.txt" : "backups/domjobinfo_none.txt"), 0}
      end
      fake = FakeS3.new
      expect_raises(Hotdish::Backups::Error) { CheckpointSpec.backup(fake, 2, Hotdish::HostTypes::ChainPlan.new(true)) }
      libvirt.checkpoints.should be_empty
      Hotdish::Backups::Checkpoints.load("web01").should be_nil
      fake.close
    end

    it "keeps no checkpoints when incremental backups are turned off" do
      libvirt = CheckpointSpec::Libvirt.new
      CheckpointSpec.prepare(libvirt)
      libvirt.checkpoints << "hotdish-20261201T030100Z-1" << "someone-elses"
      fake = FakeS3.new
      manifest = CheckpointSpec.backup(fake, 2, Hotdish::HostTypes::ChainPlan.new(false))
      manifest.checkpoint.should be_nil
      libvirt.checkpoints.should eq(["someone-elses"])
      libvirt.begins.last.should eq({"", nil})
      fake.close
    end
  end

  describe "invalidate" do
    it "forgets the record and removes our checkpoints, falling back to metadata only" do
      libvirt = CheckpointSpec::Libvirt.new
      runner = CheckpointSpec.prepare(libvirt)
      libvirt.checkpoints << "hotdish-20261201T030100Z-1"
      piece = Hotdish::HostTypes::ChainPiece.new(CheckpointSpec.prefix(1), "a" * 64, 1_i64, 1_i64, 1_i64)
      Hotdish::Backups::Checkpoints.save(Hotdish::Backups::Checkpoints::State.new("web01", "hotdish-20261201T030100Z-1", CheckpointSpec.prefix(1), "/d", 1_i64, 0_i64, [piece]))
      runner.handle("virsh", ["checkpoint-delete"]) do |args|
        libvirt.deleted << args
        args.includes?("--metadata") ? {"", 0} : {"error: bitmap 'x' not found in backing chain", 1}
      end
      reporter = Hotdish::Jobs::MemoryReporter.new
      Hotdish::Backups::Checkpoints.invalidate("web01", "a snapshot is being taken", reporter)
      Hotdish::Backups::Checkpoints.load("web01").should be_nil
      libvirt.deleted.should eq([["checkpoint-delete", "web01", "hotdish-20261201T030100Z-1"], ["checkpoint-delete", "web01", "hotdish-20261201T030100Z-1", "--metadata"]])
      reporter.lines.join.should contain("a snapshot is being taken, so the next backup of web01 is a full one")
    end
  end

  describe "agent_plan" do
    it "plans from what this server recorded" do
      BackupSpecSupport.use_paths
      now = Time.utc
      Hotdish::Backups::Checkpoints.agent_plan("web01", 7, now).should eq(Hotdish::HostTypes::ChainPlan.new(true))
      Hotdish::Backups::Checkpoints.agent_plan("web01", 0, now).should eq(Hotdish::HostTypes::ChainPlan.new(false))
      piece = Hotdish::HostTypes::ChainPiece.new(CheckpointSpec.prefix(1), "a" * 64, 1_i64, 1_i64, 1_i64)
      state = Hotdish::Backups::Checkpoints::State.new("web01", "hotdish-20261201T030100Z-1", CheckpointSpec.prefix(1), "/d", 1_i64, now.to_unix - 2 * 86_400, [piece])
      Hotdish::Backups::Checkpoints.save(state)
      Hotdish::Backups::Checkpoints.agent_plan("web01", 7, now).parent.should eq(state.parent)
      Hotdish::Backups::Checkpoints.agent_plan("web01", 2, now).parent.should be_nil
    end
  end

  describe "restoring a chain" do
    it "applies the full backup and every incremental in order, checking each one", tags: "pipeline" do
      pending!("zstd, qemu-img and qemu-io are needed") unless CheckpointSpec::CHAIN_TOOLS
      BackupSpecSupport.use_paths
      BackupSpecSupport.use_fake_age
      Hotdish::Shell.runner = Hotdish::Shell::ProcessRunner.new
      work = SpecSupport.tmpdir
      base = File.join(work, "base.qcow2")
      one = File.join(work, "one.qcow2")
      two = File.join(work, "two.qcow2")
      raw = File.join(work, "base.raw")
      File.write(raw, Random::Secure.random_bytes(2 * 1024 * 1024))
      CheckpointSpec.sh("qemu-img", ["convert", "-f", "raw", "-O", "qcow2", raw, base])
      CheckpointSpec.sh("qemu-img", ["create", "-q", "-f", "qcow2", "-b", base, "-F", "qcow2", one])
      CheckpointSpec.sh("qemu-io", ["-f", "qcow2", "-c", "write -P 0x5a 0 64k", "-c", "write -z 1M 128k", one])
      CheckpointSpec.sh("qemu-img", ["create", "-q", "-f", "qcow2", "-b", one, "-F", "qcow2", two])
      CheckpointSpec.sh("qemu-io", ["-f", "qcow2", "-c", "write -P 0x6b 32k 64k", "-c", "write -z 0 4k", "-c", "write -P 0x7c 1536k 64k", two])
      expected_one = File.join(work, "expected_one.qcow2")
      expected_two = File.join(work, "expected_two.qcow2")
      CheckpointSpec.sh("qemu-img", ["convert", "-O", "qcow2", one, expected_one])
      CheckpointSpec.sh("qemu-img", ["convert", "-O", "qcow2", two, expected_two])
      CheckpointSpec.sh("qemu-img", ["rebase", "-u", "-b", "", two])
      CheckpointSpec.sh("qemu-img", ["rebase", "-u", "-b", "", one])

      fake = FakeS3.new
      client = Hotdish::S3::Client.new(fake.target)
      reporter = Hotdish::Jobs::MemoryReporter.new
      pieces = [base, one, two].each_with_index.map do |(path, index)|
        prefix = CheckpointSpec.prefix(index + 1)
        uploaded = Hotdish::Backups::Transfer.upload_file(client, path, prefix + "disk.qcow2.zst.age", "age1recipient", reporter)
        client.put(prefix + "manifest.json", "{}")
        client.put(prefix + "domain.xml", "<domain/>")
        Hotdish::HostTypes::ChainPiece.new(prefix, uploaded.upload.sha256, uploaded.upload.bytes, 2 * 1024 * 1024_i64, File.size(path))
      end.to_a
      identity = File.join(work, "identity")
      File.write(identity, "AGE-SECRET-KEY-STUB\n")
      build = ->(chain : Array(Hotdish::HostTypes::ChainPiece), dest : String, source : Hotdish::S3::Client | Hotdish::S3::UrlReader, urls : Hotdish::HostTypes::RestoreUrls?) do
        target = chain.last
        request = Hotdish::HostTypes::RestoreRequest.new(Hotdish::HostTypes::RestoreMode::Drill, "web01", "drill", target.object_prefix, urls ? nil : fake.target, "", nil, 1, 128_i64, "generic", "kvm",
          target.sha256, target.size_bytes, target.virtual_size, target.source_bytes, urls, chain[0...-1])
        built = Hotdish::Backups::LocalPipeline.spec_fetch(source, request, identity, File.join(work, dest), Hotdish::Jobs::MemoryReporter.new)
        File.rename(built, File.join(work, dest))
        File.join(work, dest)
      end

      CheckpointSpec.same?(build.call(pieces[0, 2], "restored_one.qcow2", client, nil), expected_one).should be_true
      CheckpointSpec.same?(build.call(pieces, "restored_two.qcow2", client, nil), expected_two).should be_true
      CheckpointSpec.same?(File.join(work, "restored_one.qcow2"), expected_two).should be_false
      Dir.children(work).none?(&.ends_with?(".piece")).should be_true

      bad = pieces.dup
      bad[1] = bad[1].copy_with(sha256: "0" * 64)
      expect_raises(Hotdish::Backups::Error, /checksum mismatch on #{Regex.escape(pieces[1].object_prefix)}/) { build.call(bad, "bad.qcow2", client, nil) }
      Dir.children(work).select { |name| name.starts_with?("bad.qcow2") }.should be_empty

      sized = pieces.dup
      sized[0] = sized[0].copy_with(virtual_size: 1_i64)
      expect_raises(Hotdish::Backups::Error, /different disk sizes/) { build.call(sized, "sized.qcow2", client, nil) }

      ttl = 1.hour
      target = pieces.last
      urls = Hotdish::S3::Presign.restore_urls(fake.target, target.object_prefix, Hotdish::Backups::Naming::RESTORE_OBJECTS, ttl)
      urls = urls.copy_with(pieces: pieces[0, 2].to_h { |piece| {piece.object_prefix, Hotdish::S3::Presign.url(fake.target, piece.object_prefix + "disk.qcow2.zst.age", ttl)} })
      reader = Hotdish::S3::UrlReader.new(urls, target.object_prefix)
      CheckpointSpec.same?(build.call(pieces, "via_links.qcow2", reader, urls), expected_two).should be_true
      fake.presigned.count(&.includes?(pieces[0].object_prefix)).should be > 0
      fake.close
    end

    it "refuses links that leave out a piece of the chain" do
      BackupSpecSupport.use_paths
      piece = Hotdish::HostTypes::ChainPiece.new(CheckpointSpec.prefix(1), "a" * 64, 1_i64, 1_i64, 1_i64)
      urls = Hotdish::HostTypes::RestoreUrls.new({"manifest.json" => "http://x/m", "domain.xml" => "http://x/d", "disk.qcow2.zst.age" => "http://x/k"}, Time.utc.to_unix + 60)
      request = Hotdish::HostTypes::RestoreRequest.new(Hotdish::HostTypes::RestoreMode::Drill, "web01", "drill", CheckpointSpec.prefix(2), nil, "", nil, 1, 128_i64, "generic", "kvm",
        "b" * 64, 1_i64, 1_i64, 1_i64, urls, [piece])
      expect_raises(Hotdish::Backups::Error, /download links for 1 earlier backup/) do
        Hotdish::Backups::LocalPipeline.restore_source(request, Hotdish::Jobs::MemoryReporter.new)
      end
    end
  end
end
