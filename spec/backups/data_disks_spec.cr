require "../spec_helper"
require "../../src/hotdish/backups/local_pipeline"
require "./support/fake_s3"
require "./support/runner"
require "./support/tools"
require "./support/stubs"

module DataDiskBackupSpec
  TOOLS  = BackupSpecSupport.which("zstd") && BackupSpecSupport.which("qemu-img")
  PREFIX = "hotdish/web01/20261201T030405Z-9/"
  DF     = "Filesystem     1024-blocks      Used Available Capacity Mounted on\n/dev/vda1        103081248  21312512  76468256      22% /var/lib/hotdish\n"
  EXTRA  = <<-XML
    <disk type='file' device='disk'>
      <driver name='qemu' type='qcow2' discard='unmap'/>
      <source file='/var/lib/hotdish/host/disks/web01_data.qcow2' index='3'/>
      <backingStore/>
      <target dev='vdb' bus='virtio'/>
      <serial>data</serial>
      <alias name='virtio-disk1'/>
    </disk>
    <disk type='file' device='disk'>
      <driver name='qemu' type='qcow2' discard='unmap'/>
      <source file='/var/lib/hotdish/host/disks/web01_logs.qcow2' index='4'/>
      <backingStore/>
      <target dev='vdc' bus='virtio'/>
      <serial>logs</serial>
      <alias name='virtio-disk2'/>
    </disk>
    <disk type='file' device='cdrom'>
    XML

  def self.domain_xml(root : String = "/var/lib/hotdish") : String
    SpecSupport.fixture("backups/domain_live.xml").sub("<disk type='file' device='cdrom'>", EXTRA).gsub("/var/lib/hotdish", root)
  end

  def self.runner(xml : String) : ScriptedRunner
    runner = ScriptedRunner.new
    runner.passthrough("qemu-img")
    runner.on("df", stdout: DF)
    runner.on("virsh", ["dumpxml"], stdout: xml)
    runner.on("virsh", ["domstate"], stdout: "running\n")
    runner.on("virsh", ["domblkinfo"], stdout: "Capacity:       33554432\nAllocation:     1000\nPhysical:       2000\n")
    runner.on("virsh", ["domfsfreeze"], stdout: "Froze 2 filesystem(s)\n")
    runner.on("virsh", ["domfsthaw"], stdout: "Thawed 2 filesystem(s)\n")
    runner.on("virsh", ["domjobabort"])
    runner.on("sudo", ["-n", Hotdish::Paths.helper, "own-backup-copy"])
    runner.on("virsh", ["qemu-agent-command"], stdout: %({"return":{}}\n))
    runner.on("virsh", ["dominfo"], exit_code: 1)
    remaining = ["Unbounded", "None"]
    runner.handle("virsh", ["domjobinfo"]) do |args|
      if args.includes?("--completed")
        {SpecSupport.fixture("backups/domjobinfo_completed.txt"), 0}
      else
        state = remaining.size > 1 ? remaining.shift : remaining.first
        {state == "None" ? SpecSupport.fixture("backups/domjobinfo_none.txt") : SpecSupport.fixture("backups/domjobinfo_active.txt"), 0}
      end
    end
    runner.handle("virsh", ["backup-begin"]) do |args|
      plan = XML.parse(File.read(args[args.index("--backupxml").not_nil! + 1]))
      plan.xpath_nodes("//disk[@backup='yes']/target").each { |target| BackupSpecSupport.write_into_qcow2(target["file"]) }
      {"Backup started\n", 0}
    end
    runner
  end

  def self.prepare(runner : ScriptedRunner) : ScriptedRunner
    BackupSpecSupport.use_paths
    BackupSpecSupport.use_fake_age
    Hotdish::Backups::Tools.poll_interval = 10.milliseconds
    Hotdish::Backups::Tools.ping_interval = 10.milliseconds
    Hotdish::Backups::Tools.thaw_retry_delay = 0.seconds
    Hotdish::Backups::Hooks.alert = ->(rule_key : String, subject : String, message : String) { nil }
    Hotdish::Shell.runner = runner
    runner
  end

  def self.backup(fake : FakeS3) : Hotdish::HostTypes::BackupResult
    request = Hotdish::HostTypes::BackupRequest.new("web01", PREFIX, fake.target, "age1recipient", {"ip" => "10.0.0.5"})
    Hotdish::Backups::LocalPipeline.backup(request, Hotdish::Jobs::MemoryReporter.new)
  end

  def self.restore_request(fake : FakeS3, result : Hotdish::HostTypes::BackupResult, mode : Hotdish::HostTypes::RestoreMode, target : String, network : Hotdish::HostTypes::NetworkSpec? = nil) : Hotdish::HostTypes::RestoreRequest
    manifest = Hotdish::Backups::Manifest.parse(result.manifest)
    disks = manifest.disks.map { |entry| Hotdish::HostTypes::RestoreDisk.new(entry.name, entry.object, entry.sha256, entry.size_bytes, entry.virtual_size, entry.source_bytes) }
    Hotdish::HostTypes::RestoreRequest.new(mode, "web01", target, PREFIX, fake.target, "AGE-SECRET-KEY-STUB", network, 2, 2048_i64, "ubuntu24.04", "kvm", result.sha256, result.size_bytes, manifest.source_disk_virtual_size, manifest.source_disk_bytes, data_disks: disks)
  end
end

describe "backups with extra disks" do
  after_each { BackupSpecSupport.restore_tools }

  it "backs up every disk in one job and restores both as a new vm", tags: "pipeline" do
    pending!("zstd and qemu-img are needed") unless DataDiskBackupSpec::TOOLS
    fake = FakeS3.new
    runner = DataDiskBackupSpec.prepare(DataDiskBackupSpec.runner(DataDiskBackupSpec.domain_xml))
    result = DataDiskBackupSpec.backup(fake)

    prefix = DataDiskBackupSpec::PREFIX
    fake.objects.keys.sort.should eq([
      "#{prefix}disk-data.qcow2.zst.age", "#{prefix}disk-logs.qcow2.zst.age", "#{prefix}disk.qcow2.zst.age", "#{prefix}domain.xml", "#{prefix}manifest.json",
    ])
    begins = runner.calls.select { |call| call.command == "virsh" && call.args.first == "backup-begin" }
    begins.size.should eq(1)
    owned = runner.calls.select { |call| call.command == "sudo" && call.args[2]? == "own-backup-copy" }.map { |call| File.basename(call.args.last) }
    owned.size.should eq(3)
    owned.count(&.ends_with?("Z.qcow2")).should eq(1)
    owned.count(&.ends_with?("Z-data.qcow2")).should eq(1)
    owned.count(&.ends_with?("Z-logs.qcow2")).should eq(1)
    manifest = Hotdish::Backups::Manifest.parse(result.manifest)
    manifest.disks.map(&.name).should eq(["data", "logs"])
    manifest.disks.map(&.target).should eq(["vdb", "vdc"])
    manifest.disks.each do |entry|
      object = fake.objects["#{prefix}#{entry.object}"]
      entry.size_bytes.should eq(object.size)
      entry.sha256.should eq(Digest::SHA256.hexdigest(object))
      entry.virtual_size.should eq(2000384)
    end
    Dir.children(Hotdish::Paths.scratch).should be_empty

    runner.on("virt-customize", [] of String)
    defined_xml = ""
    runner.handle("virsh", ["define"]) do |args|
      defined_xml = File.read(args[1])
      {"Domain defined\n", 0}
    end
    runner.on("virsh", ["start"])
    runner.on("virsh", ["autostart"])
    network = Hotdish::HostTypes::NetworkSpec.new("br0", "52:54:00:aa:bb:cc", "192.168.10.77", 24, "192.168.10.1", ["1.1.1.1"])
    request = DataDiskBackupSpec.restore_request(fake, result, Hotdish::HostTypes::RestoreMode::AsNew, "web02", network)
    Hotdish::Backups::LocalPipeline.restore(request, Hotdish::Jobs::MemoryReporter.new)

    {"data", "logs"}.each do |name|
      path = Hotdish::Paths.data_disk("web02", name)
      File.exists?(path).should be_true
      Process.run("qemu-img", ["check", path], output: Process::Redirect::Close).success?.should be_true
    end
    doc = XML.parse(defined_xml)
    disks = doc.xpath_nodes("/domain/devices/disk")
    disks.map { |disk| disk.xpath_node("target").not_nil!["dev"] }.should eq(["vda", "vdb", "vdc"])
    disks[1].xpath_node("source").not_nil!["file"].should eq(Hotdish::Paths.data_disk("web02", "data"))
    disks[1].xpath_node("serial").not_nil!.content.should eq("data")
    disks[2].xpath_node("serial").not_nil!.content.should eq("logs")
    fake.close
  end

  it "swaps every disk in place and puts them all back when the vm won't start", tags: "pipeline" do
    pending!("zstd and qemu-img are needed") unless DataDiskBackupSpec::TOOLS
    fake = FakeS3.new
    runner = DataDiskBackupSpec.prepare(DataDiskBackupSpec.runner(DataDiskBackupSpec.domain_xml))
    result = DataDiskBackupSpec.backup(fake)
    runner.on("virsh", ["dumpxml"], stdout: DataDiskBackupSpec.domain_xml(Hotdish::Paths.root))
    paths = [Hotdish::Paths.disk("web01"), Hotdish::Paths.data_disk("web01", "data"), Hotdish::Paths.data_disk("web01", "logs")]
    paths.each { |path| File.write(path, "old #{File.basename(path)}") }
    running = false
    starts = 0
    runner.handle("virsh", ["domstate"]) { |_| {running ? "running\n" : "shut off\n", 0} }
    runner.handle("virsh", ["start"]) do |_|
      starts += 1
      if starts == 1
        {"", 1}
      else
        running = true
        {"Domain started\n", 0}
      end
    end
    runner.handle("virsh", ["destroy"]) do |_|
      running = false
      {"", 0}
    end
    request = DataDiskBackupSpec.restore_request(fake, result, Hotdish::HostTypes::RestoreMode::InPlace, "web01")
    expect_raises(Exception) { Hotdish::Backups::LocalPipeline.restore(request, Hotdish::Jobs::MemoryReporter.new) }
    paths.each { |path| File.read(path).should eq("old #{File.basename(path)}") }
    running = false

    Hotdish::Backups::LocalPipeline.restore(request, Hotdish::Jobs::MemoryReporter.new)
    paths.each do |path|
      File.read(path).should_not eq("old #{File.basename(path)}")
      File.exists?(path + ".pre-restore").should be_false
    end
    fake.close
  end

  it "refuses an in place restore when the vm lost one of the backed up disks" do
    fake = FakeS3.new
    xml = DataDiskBackupSpec.domain_xml
    runner = DataDiskBackupSpec.prepare(DataDiskBackupSpec.runner(xml))
    runner.on("virsh", ["dumpxml"], stdout: SpecSupport.fixture("backups/domain_live.xml").gsub("/var/lib/hotdish", Hotdish::Paths.root))
    File.write(Hotdish::Paths.disk("web01"), "old")
    fake.objects["#{DataDiskBackupSpec::PREFIX}manifest.json"] = "{}".to_slice
    disk = Hotdish::HostTypes::RestoreDisk.new("data", "disk-data.qcow2.zst.age", "abc", 10_i64, 20_i64, 30_i64)
    request = Hotdish::HostTypes::RestoreRequest.new(Hotdish::HostTypes::RestoreMode::InPlace, "web01", "web01", DataDiskBackupSpec::PREFIX, fake.target, "AGE-SECRET-KEY-STUB", nil, 2, 2048_i64, "ubuntu24.04", "kvm", "abc", 10_i64, 20_i64, 30_i64, data_disks: [disk])
    expect_raises(Hotdish::Backups::Error, "the backup has a disk called data that web01 no longer has, so it can't be restored in place. Restore it as a new VM instead") do
      Hotdish::Backups::LocalPipeline.restore(request, Hotdish::Jobs::MemoryReporter.new)
    end
    File.read(Hotdish::Paths.disk("web01")).should eq("old")
    fake.close
  end

  it "refuses disk names and objects Hot Dish doesn't write" do
    fake = FakeS3.new
    DataDiskBackupSpec.prepare(DataDiskBackupSpec.runner(DataDiskBackupSpec.domain_xml))
    bad = Hotdish::HostTypes::RestoreDisk.new("data", "../disk.qcow2.zst.age", "abc", 10_i64, 20_i64, 30_i64)
    request = Hotdish::HostTypes::RestoreRequest.new(Hotdish::HostTypes::RestoreMode::AsNew, "web01", "web02", DataDiskBackupSpec::PREFIX, fake.target, "AGE-SECRET-KEY-STUB", nil, 2, 2048_i64, "ubuntu24.04", "kvm", "abc", 10_i64, 20_i64, 30_i64, data_disks: [bad])
    expect_raises(Hotdish::Backups::Error, /isn't an object name Hot Dish writes for a disk/) { Hotdish::Backups::LocalPipeline.restore(request, Hotdish::Jobs::MemoryReporter.new) }
    fake.close
  end

  it "reads data disks out of the domain by serial, skipping the cdrom" do
    xml = DataDiskBackupSpec.domain_xml
    primary = Hotdish::Backups::DomainXml.primary_disk(xml, "/var/lib/hotdish/host/disks/web01.qcow2")
    Hotdish::Backups::DomainXml.data_disks(xml, primary).should eq([
      Hotdish::Backups::DomainXml::DataDisk.new("data", "vdb", "/var/lib/hotdish/host/disks/web01_data.qcow2"),
      Hotdish::Backups::DomainXml::DataDisk.new("logs", "vdc", "/var/lib/hotdish/host/disks/web01_logs.qcow2"),
    ])
    xml = Hotdish::Backups::BackupXml.build(Hotdish::Backups::DomainXml.disks(xml), {"vda" => "/s/a.qcow2", "vdb" => "/s/b.qcow2"})
    doc = XML.parse(xml)
    doc.xpath_nodes("//disk[@backup='yes']").map(&.["name"]).should eq(["vda", "vdb"])
    doc.xpath_nodes("//disk[@backup='no']").map(&.["name"]).should eq(["vdc"])
  end
end
