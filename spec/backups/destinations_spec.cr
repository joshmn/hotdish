require "../spec_helper"
require "../../src/hotdish/backups/**"
require "../auth/route_support"
require "./support/fake_s3"
require "./support/runner"
require "./support/stubs"
require "./support/tools"

private module DestinationSupport
  alias BK = Hotdish::Backups
  alias HT = Hotdish::HostTypes

  def self.sftp : HT::SftpTarget
    HT::SftpTarget.new("12345.rsync.net", 22, "12345", "hotdish", "-----BEGIN OPENSSH PRIVATE KEY-----\nPRIVATE-FIXTURE\n-----END OPENSSH PRIVATE KEY-----", "ssh-ed25519 AAAA")
  end

  def self.actor : Hotdish::Audit::Actor
    Hotdish::Audit::Actor.new("josh", "127.0.0.1")
  end

  def self.add : Int64
    BK::Destinations.add("Offsite", "rsync.net", sftp, actor)
  end

  def self.with_stores(&)
    one = FakeS3.new
    two = FakeS3.new
    a = BK::Destinations.add("First", "s3", one.target("primary"), actor)
    b = BK::Destinations.add("Second", "s3", two.target("mirror"), actor)
    BK::Destinations.select([a, b], actor)
    yield one, two, [a, b].map { |id| BK::Destinations.resolve(id) }
  ensure
    one.try(&.close)
    two.try(&.close)
  end
end

describe Hotdish::Backups::Destinations do
  it "can replace the verified host key without replacing the login key" do
    BackupSpecSupport.reset
    id = DestinationSupport.add
    browser = signed_in_browser
    host_key = "ecdsa-sha2-nistp256 AAAA"
    form = {"_csrf" => browser.csrf, "operation" => "rotate", "id" => id.to_s, "host_key" => host_key}
    browser.post("/system/integrations/destinations", form).status.should eq(302)
    Hotdish::Backups::Destinations.resolve(id).ssh.should eq(DestinationSupport.sftp.copy_with(host_key: host_key))
  end

  it "stores encrypted keys, supports overrides and never echoes credentials" do
    BackupSpecSupport.reset
    browser = signed_in_browser
    path = "/system/integrations/destinations"
    ssh = DestinationSupport.sftp
    browser.get(path).body.should contain("rsync.net")
    browser.post(path, {"_csrf" => browser.csrf, "operation" => "add", "name" => "Offsite", "kind" => "rsync.net", "host" => ssh.host, "user" => ssh.user, "port" => "22", "secret" => ssh.private_key, "host_key" => ssh.host_key, "prefix" => ssh.directory}).status.should eq(302)
    id = Hotdish::Backups::Destinations.selected.first
    Hotdish::Backups::Destinations.resolve(id).sftp.should eq(ssh)
    Hotdish.db.reader.query_one("SELECT config FROM backup_destinations WHERE id = ?", id, as: String).should_not contain("PRIVATE-FIXTURE")
    body = browser.get(path).body
    body.should contain("Offsite")
    body.should_not contain("PRIVATE-FIXTURE")
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM audit_log WHERE details LIKE '%PRIVATE-FIXTURE%'", as: Int64).should eq(0)
    BackupSpecSupport.configure_s3
    vm = BackupSpecSupport.add_vm
    browser.post("/backups/vms/web01/destinations", {"_csrf" => browser.csrf, "destinations[]" => "0"}).status.should eq(302)
    Hotdish::Backups::Destinations.selected(vm).should eq([0_i64])
    browser.post("/backups/vms/web01/destinations", {"_csrf" => browser.csrf, "defaults" => "1"}).status.should eq(302)
    Hotdish::Backups::Destinations.selected(vm).should eq([id])
  end

  it "rejects unsafe folders and unverified host keys" do
    target = DestinationSupport.sftp
    ["../escape", "safe/../escape", "/root", "unsafe\nname", ".zfs/snapshot", ""].each do |folder|
      expect_raises(Hotdish::Backups::ValidationError) { Hotdish::Backups::SftpClient.validate(target.copy_with(directory: folder)) }
    end
    expect_raises(Hotdish::Backups::ValidationError) { Hotdish::Backups::SftpClient.validate(target.copy_with(host_key: "")) }
  end

  it "round trips SFTP-only requests and records the destination for a manual backup" do
    BackupSpecSupport.reset
    id = DestinationSupport.add
    vm = Hotdish::VMs::Repo.find?(BackupSpecSupport.add_vm).as(Hotdish::VMs::VM)
    host = BackupSpecSupport::StubHost.new(1_i64, "local")
    Hotdish::Hosts.register(host)
    host.results << ->(request : Hotdish::HostTypes::BackupRequest) do
      parsed = Hotdish::HostTypes::BackupRequest.from_json(request.to_json)
      parsed.targets.first.sftp.should eq(DestinationSupport.sftp)
      copies = parsed.targets.map { |target| Hotdish::HostTypes::BackupCopy.new(target.id, true) }
      Hotdish::HostTypes::BackupResult.new(request.object_prefix, 123_i64, "ab" * 32, 42_i64, "{}", copies)
    end
    job = Hotdish::Backups::Service.backup_now(vm, DestinationSupport.actor)
    BackupSpecSupport.wait_idle
    row = Hotdish::Backups::Store.backup_for_job(job).as(Hotdish::Backups::Backup)
    row.status.should eq("succeeded")
    BackupSpecSupport.configure_s3
    Hotdish::Backups::Destinations.select([0_i64], DestinationSupport.actor)
    Hotdish::Backups::Copies.source(row).id.should eq(id)
    expect_raises(Hotdish::Backups::ValidationError) { Hotdish::Backups::Destinations.remove(id, "Offsite", DestinationSupport.actor) }
  end

  it "authorizes a cross-host link for one host and one file until expiry" do
    proxy = Hotdish::Backups::RestoreProxy
    key = "vm/20261201T030405Z-1/disk.qcow2.zst.age"
    url = proxy.url(42_i64, DestinationSupport.add, key, Time.utc.to_unix + 100)
    token = url.split('/').last
    proxy.open(token, 42_i64).try(&.key).should eq(key)
    proxy.open(token, 43_i64).should be_nil
    proxy.open("x" + token, 42_i64).should be_nil
    expired = proxy.url(42_i64, 1_i64, key, Time.utc.to_unix - 1)
    proxy.open(expired.split('/').last, 42_i64).should be_nil
    url.should_not contain("PRIVATE-FIXTURE")
  end
end

describe Hotdish::Backups::SftpClient do
  it "requests the pinned host key type and still verifies the exact key" do
    previous = Hotdish::Shell.runner
    runner = ScriptedRunner.new
    Hotdish::Shell.runner = runner
    runner.on("rclone", ["help", "backend", "sftp"], "--sftp-host-key-algorithms")
    {"ssh-ed25519" => "ssh-ed25519", "ecdsa-sha2-nistp256" => "ecdsa-sha2-nistp256", "ssh-rsa" => "rsa-sha2-512 rsa-sha2-256"}.each do |type, algorithms|
      target = DestinationSupport.sftp.copy_with(host_key: "#{type} AAAA")
      runner.handle("rclone", ["lsjson"]) do |args|
        args[args.index!("--sftp-host-key-algorithms") + 1].should eq(algorithms)
        path = args[args.index!("--sftp-known-hosts-file") + 1]
        File.read(path).strip.should eq("#{target.host} #{target.host_key}")
        {"{\"IsDir\":false,\"Size\":42}", 0}
      end
      client = Hotdish::Backups::SftpClient.new(target)
      2.times { client.head("hotdish/file").should eq(42) }
    end
    runner.count("rclone", "help").should eq(3)
  ensure
    Hotdish::Shell.runner = previous if previous
  end

  it "keeps verification on and explains a mismatch with older rclone" do
    previous = Hotdish::Shell.runner
    runner = ScriptedRunner.new
    Hotdish::Shell.runner = runner
    runner.on("rclone", ["help"], "--sftp-known-hosts-file")
    runner.on("rclone", ["lsjson"], stderr: "knownhosts: key mismatch", exit_code: 1)
    client = Hotdish::Backups::SftpClient.new(DestinationSupport.sftp)
    expect_raises(Hotdish::Backups::Error, /Upgrade to rclone/) { client.head("hotdish/file") }
    runner.calls.last.args.should contain("--sftp-known-hosts-file")
    runner.calls.last.args.should_not contain("--sftp-host-key-algorithms")
  ensure
    Hotdish::Shell.runner = previous if previous
  end
end

describe Hotdish::Backups::Mirrors do
  it "stops before touching the VM or purging a prefix when the host lacks rclone" do
    previous = Hotdish::Shell.runner
    runner = ScriptedRunner.new
    runner.on("rclone", ["help", "backend", "sftp"], exit_code: 127)
    Hotdish::Shell.runner = runner
    target = Hotdish::HostTypes::BackupTarget.new(1_i64, "Offsite", sftp: DestinationSupport.sftp)
    request = Hotdish::HostTypes::BackupRequest.new("web01", "web01/20261201T030405Z-1/", nil, "age1recipient", {} of String => String, stream: true, destinations: [target])
    expect_raises(Hotdish::Backups::Error, /sudo apt install rclone/) do
      Hotdish::Backups::LocalPipeline.backup(request, Hotdish::Jobs::MemoryReporter.new)
    end
    runner.calls.map(&.command).should eq(["rclone"])
    runner.ran?("rclone", "help", "backend", "sftp").should be_true
  ensure
    Hotdish::Shell.runner = previous if previous
  end

  it "still uploads to S3 and skips cleanup on the unavailable SFTP destination" do
    previous = Hotdish::Shell.runner
    runner = ScriptedRunner.new
    runner.on("rclone", ["help"], exit_code: 127)
    Hotdish::Shell.runner = runner
    fake = FakeS3.new
    target = Hotdish::HostTypes::BackupTarget.new(1_i64, "Offsite", sftp: DestinationSupport.sftp)
    mirrors = Hotdish::Backups::Mirrors.new([target, Hotdish::HostTypes::BackupTarget.legacy(fake.target)], Hotdish::Jobs::MemoryReporter.new)
    mirrors.upload_stream("key", IO::Memory.new("healthy")) { }
    mirrors.discard("web01/20261201T030405Z-1/")
    mirrors.copies.map(&.success).should eq([false, true])
    fake.objects["key"].should eq("healthy".to_slice)
    runner.calls.map(&.command).should eq(["rclone"])
  ensure
    Hotdish::Shell.runner = previous if previous
    fake.try(&.close)
  end

  it "streams identical data, counts both copies, restores from the remaining one and prunes both" do
    BackupSpecSupport.reset
    DestinationSupport.with_stores do |one, two, targets|
      vm_id = BackupSpecSupport.add_vm
      id, prefix = Hotdish::Backups::Store.begin_backup(1_i64, vm_id, "web01", "manual", "", Time.utc, targets).as({Int64, String})
      reporter = Hotdish::Jobs::MemoryReporter.new
      mirrors = Hotdish::Backups::Mirrors.new(targets, reporter)
      data = Random::Secure.random_bytes(512 * 1024)
      key = prefix + "disk.qcow2.zst.age"
      calls = 0
      upload = mirrors.upload_stream(key, IO::Memory.new(data), before_complete: -> { calls += 1; nil }) { }
      calls.should eq(1)
      upload.sha256.should eq(Digest::SHA256.hexdigest(data))
      one.objects["primary/" + key].should eq(data)
      two.objects["mirror/" + key].should eq(data)
      mirrors.verify(key, upload.bytes)
      mirrors.put(prefix + "domain.xml", "<domain/>")
      mirrors.put(prefix + "manifest.json", "{}")
      result = Hotdish::HostTypes::BackupResult.new(prefix, upload.bytes, upload.sha256, 50_i64, "{}", mirrors.copies)
      Hotdish::Backups::Store.succeed_backup(id, result).should be_true
      Hotdish::Backups::Store.stored_bytes(vm_id).should eq(2 * upload.bytes)
      row = Hotdish::Backups::Store.backup(id).as(Hotdish::Backups::Backup)
      one.objects.delete("primary/" + key)
      Hotdish::Backups::Copies.source(row, probe: true).id.should eq(targets.last.id)
      Hotdish::Backups::Pruner.delete(nil, row, reporter)
      one.objects.should be_empty
      two.objects.should be_empty
    end
  end

  it "keeps a verified copy when its peer fails" do
    DestinationSupport.with_stores do |one, two, targets|
      one.fail_status = 403
      one.fail_next = 5
      mirrors = Hotdish::Backups::Mirrors.new(targets, Hotdish::Jobs::MemoryReporter.new)
      mirrors.upload_stream("key", IO::Memory.new("healthy")) { }
      mirrors.copies.map(&.success).should eq([false, true])
      two.objects["mirror/key"].should eq("healthy".to_slice)
    end
  end

  it "publishes nothing when the upstream producer fails" do
    DestinationSupport.with_stores do |one, two, targets|
      mirrors = Hotdish::Backups::Mirrors.new(targets, Hotdish::Jobs::MemoryReporter.new)
      check = -> : Nil { raise Hotdish::Backups::Error.new("compression failed") }
      expect_raises(Hotdish::Backups::Error, /compression failed/) { mirrors.upload_stream("key", IO::Memory.new("short"), before_complete: check) { } }
      one.objects.should be_empty
      two.objects.should be_empty
    end
  end
end

describe "per-destination transfers" do
  it "shares the upload limit across concurrent S3 parts and applies a separate download limit" do
    fake = FakeS3.new
    options = Hotdish::HostTypes::TransferOptions.new(3, 8, 2048, 4096)
    client = Hotdish::S3::Client.new(fake.target, 262144_i64, transfer: options)
    data = Random::Secure.random_bytes(1024 * 1024)
    progress = [] of Int64
    started = Time.instant
    upload = client.upload_stream("disk", IO::Memory.new(data)) { |sent| progress << sent }
    (Time.instant - started).should be >= 450.milliseconds
    fake.simultaneous_puts.should be > 1
    fake.simultaneous_puts.should be <= 3
    upload.parts.should eq(4)
    progress.should eq(progress.sort)
    fake.objects["disk"].should eq(data)
    sink = IO::Memory.new
    started = Time.instant
    client.download_stream("disk", sink) { }
    (Time.instant - started).should be >= 220.milliseconds
    sink.to_slice.should eq(data)
  ensure
    fake.try(&.close)
  end

  it "stores independent options, validates limits and sends one config per destination" do
    BackupSpecSupport.reset
    BackupSpecSupport.configure_s3
    id = DestinationSupport.add
    browser = signed_in_browser
    form = {"_csrf" => browser.csrf, "operation" => "tune", "id" => id.to_s, "concurrency" => "128", "upload_kib" => "2048", "download_kib" => "4096", "part_mib" => "64"}
    path = "/system/integrations/destinations"
    browser.post(path, form).status.should eq(302)
    options = Hotdish::HostTypes::TransferOptions.new(128, 64, 2048, 4096)
    Hotdish::Backups::Destinations.resolve(id).transfer.should eq(options)
    browser.get(path).body.should contain(%(value="2048"))
    Hotdish::Backups::Destinations.resolve(0_i64).transfer.upload_kib.should eq(0)
    expect_raises(Hotdish::Backups::ValidationError) { Hotdish::Backups::Destinations.tune(0_i64, options, DestinationSupport.actor) }
    expect_raises(Hotdish::Backups::ValidationError) { Hotdish::Backups::Destinations.tune(id, options.copy_with(download_kib: -1), DestinationSupport.actor) }
    Hotdish::Backups::Destinations.select([id], DestinationSupport.actor)
    BackupSpecSupport.add_vm("web01")
    BackupSpecSupport.add_vm("web02")
    config = Hotdish::Remote::ConfigBuilder.build(1_i64)
    config.s3.should be_nil
    config.destinations.map(&.transfer).should eq([options])
    config.schedules.map(&.destination_ids).should eq([[id], [id]])
  end
end
