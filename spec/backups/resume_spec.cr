require "../spec_helper"
require "../../src/hotdish/backups/service"
require "../../src/hotdish/backups/scheduler"
require "../../src/hotdish/backups/resume"
require "./support/fake_s3"
require "./support/stubs"

private def resume_setup : BackupSpecSupport::StubHost
  BackupSpecSupport.reset
  host = BackupSpecSupport::StubHost.new(1_i64, "local")
  Hotdish::Hosts.register(host)
  BackupSpecSupport.configure_s3
  Hotdish::Jobs::Resume.reset!
  Hotdish::Backups::Resumers.install
  host
end

private def resumed_job(kind : String, vm_id : Int64, vm_name : String, params : Hash(String, String)) : Int64
  job_id = Hotdish.db.writer.exec(
    "INSERT INTO jobs (host_id, vm_id, vm_name, kind, status, params, actor, started_at) VALUES (1, ?, ?, ?, 'running', ?, 'josh', unixepoch())",
    vm_id, vm_name, kind, params.to_json
  ).last_insert_id
  Hotdish::Jobs.remember_call(job_id, "abc123abc123abc1", kind)
  job_id
end

private def running_backup(vm_id : Int64, job_id : Int64) : {Int64, String}
  id = Hotdish::Backups::Store.insert_backup(1_i64, vm_id, "web01", "manual", "pending")
  prefix = "hotdish/web01/20261201T030405Z-#{id}/"
  Hotdish.db.writer.exec("UPDATE backups SET object_prefix = ?, job_id = ? WHERE id = ?", prefix, job_id, id)
  {id, prefix}
end

private def resume_with(job_id : Int64, outcome : Hotdish::Jobs::Resume::Outcome) : Hotdish::Jobs::Job
  job = Hotdish::Jobs.find(job_id).not_nil!
  handler = Hotdish::Jobs::Resume.handler?(job.kind).not_nil!
  Hotdish::Jobs.resume(job, handler) { |reporter| handler.finish.call(job, reporter, outcome) }
  BackupSpecSupport.wait_idle
  Hotdish::Jobs.find(job_id).not_nil!
end

private def manifest_text(size : Int64) : String
  %({"version":1,"hotdish_version":"x","vm_name":"web01","created_at":"2026-12-01T03:04:05Z","ip":null,"image":null,"script":null,"disk_object":"disk.qcow2.zst.age","size_bytes":#{size},"sha256":"#{"ab" * 32}","source_disk_virtual_size":100,"source_disk_bytes":50,"compression":"zstd","encryption":"age","age_recipient":"age1","extra":{}})
end

describe "picking backup jobs back up after a panel restart" do
  after_each { Hotdish::Jobs::Resume.reset! }

  it "records the backup the host finished while the panel was down" do
    resume_setup
    vm_id = BackupSpecSupport.add_vm("web01")
    job_id = resumed_job("backup", vm_id, "web01", {"kind" => "manual"})
    backup_id, prefix = running_backup(vm_id, job_id)
    Hotdish::Monitoring::Alerts.fire("backup_failed", "vm:web01", "the last backup failed", 1_i64)
    result = Hotdish::HostTypes::BackupResult.new(prefix, 1234_i64, "ab" * 32, 99_i64, manifest_text(1234))
    job = resume_with(job_id, Hotdish::Jobs::Resume::Outcome.new(JSON.parse(result.to_json)))
    job.status.should eq("succeeded")
    backup = Hotdish::Backups::Store.backup(backup_id).not_nil!
    backup.status.should eq("succeeded")
    backup.size_bytes.should eq(1234)
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM audit_log WHERE action = 'backup.complete' AND result = 'ok'", as: Int64).should eq(1)
    BackupSpecSupport.resolved?("backup_failed").should be_true
  end

  it "fails the backup when the host reported an error" do
    resume_setup
    vm_id = BackupSpecSupport.add_vm("web01")
    job_id = resumed_job("backup", vm_id, "web01", {"kind" => "manual"})
    backup_id, _ = running_backup(vm_id, job_id)
    job = resume_with(job_id, Hotdish::Jobs::Resume::Outcome.new(error: Hotdish::Host::Error.new("upload died")))
    job.status.should eq("failed")
    backup = Hotdish::Backups::Store.backup(backup_id).not_nil!
    backup.status.should eq("failed")
    backup.error.should eq("upload died")
    BackupSpecSupport.fired("backup_failed").size.should eq(1)
  end

  it "finishes an in place restore" do
    resume_setup
    vm_id = BackupSpecSupport.add_vm("web01")
    Hotdish.db.writer.exec("UPDATE vms SET desired_state = 'stopped' WHERE id = ?", vm_id)
    job_id = resumed_job("restore", vm_id, "web01", {"backup_id" => "7", "mode" => "in_place"})
    resume_with(job_id, Hotdish::Jobs::Resume::Outcome.new(JSON::Any.new(nil))).status.should eq("succeeded")
    Hotdish.db.reader.query_one("SELECT desired_state FROM vms WHERE id = ?", vm_id, as: String).should eq("running")
    Hotdish.db.reader.query_one("SELECT details FROM audit_log WHERE action = 'backup.restored'", as: String).should contain("in_place")
  end

  it "keeps the ip and token of whoever started the job on audit rows written after a restart" do
    resume_setup
    vm_id = BackupSpecSupport.add_vm("web01")
    job_id = resumed_job("backup", vm_id, "web01", {"kind" => "manual"})
    Hotdish.db.writer.exec("UPDATE jobs SET source_ip = '203.0.113.9', token_name = 'deploy' WHERE id = ?", job_id)
    _, prefix = running_backup(vm_id, job_id)
    result = Hotdish::HostTypes::BackupResult.new(prefix, 1234_i64, "ab" * 32, 99_i64, manifest_text(1234))
    resume_with(job_id, Hotdish::Jobs::Resume::Outcome.new(JSON.parse(result.to_json))).status.should eq("succeeded")
    row = Hotdish.db.reader.query_one("SELECT actor, source_ip, token_name FROM audit_log WHERE action = 'backup.complete'", as: {String, String?, String?})
    row.should eq({"josh", "203.0.113.9", "deploy"})
    Hotdish::Audit.verify.should be_nil
  end

  it "keeps the ip on the audit row of an in place restore finished after a restart" do
    resume_setup
    vm_id = BackupSpecSupport.add_vm("web01")
    job_id = resumed_job("restore", vm_id, "web01", {"backup_id" => "7", "mode" => "in_place"})
    Hotdish.db.writer.exec("UPDATE jobs SET source_ip = '198.51.100.4' WHERE id = ?", job_id)
    resume_with(job_id, Hotdish::Jobs::Resume::Outcome.new(JSON::Any.new(nil))).status.should eq("succeeded")
    Hotdish.db.reader.query_one("SELECT source_ip FROM audit_log WHERE action = 'backup.restored'", as: String?).should eq("198.51.100.4")
  end

  it "finishes a restore as a new vm and makes it ready" do
    resume_setup
    vm_id = BackupSpecSupport.add_vm("web02", status: "provisioning")
    job_id = resumed_job("restore", vm_id, "web02", {"backup_id" => "7", "mode" => "new", "source" => "web01"})
    resume_with(job_id, Hotdish::Jobs::Resume::Outcome.new(JSON::Any.new(nil))).status.should eq("succeeded")
    Hotdish.db.reader.query_one("SELECT status || ' ' || uuid FROM vms WHERE id = ?", vm_id, as: String).should eq("ready uuid-web02")
  end

  it "locks an IPv6-only vm to its address after a restore as new that outlived the panel" do
    host = resume_setup
    Hotdish::VMs::IpPool.add_ipv6_block(1_i64, "2001:db8:5:6::/64", "fe80::1", ["2606:4700:4700::1111"], false, Hotdish::Audit::Actor.system, nil)
    vm_id = BackupSpecSupport.add_vm("web02", status: "provisioning")
    address = Hotdish::VMs::IpPool.reserve_ipv6(1_i64, vm_id, nil, Hotdish::VMs::IpPool::VlanMatch.any)
    job_id = resumed_job("restore", vm_id, "web02", {"backup_id" => "7", "mode" => "new"})
    resume_with(job_id, Hotdish::Jobs::Resume::Outcome.new(JSON::Any.new(nil))).status.should eq("succeeded")
    host.filters.should eq([{"web02", [address.address]}])
  end

  it "records the restored disks after an in place restore that outlived the panel" do
    resume_setup
    vm_id = BackupSpecSupport.add_vm("web01")
    backup_id = Hotdish::Backups::Store.insert_backup(1_i64, vm_id, "web01", "manual", "hotdish/web01/20261201T030405Z-1/")
    disk = {name: "data", target: "vdb", object: "disk-data.qcow2.zst.age", size_bytes: 40, sha256: "cd" * 32, virtual_size: 10_i64 * 1024 * 1024 * 1024, source_bytes: 80}
    manifest = manifest_text(1234).sub(%("extra":{}), %("extra":{},"disks":[#{disk.to_json}]))
    Hotdish.db.writer.exec("UPDATE backups SET status = 'succeeded', size_bytes = 1234, manifest = ? WHERE id = ?", manifest, backup_id)
    Hotdish::Backups::Store.backup(backup_id).not_nil!.total_bytes.should eq(1274)
    Hotdish::Backups::Pruner.entries_for(vm_id).map(&.size_bytes).should eq([1274])
    job_id = resumed_job("restore", vm_id, "web01", {"backup_id" => backup_id.to_s, "mode" => "in_place"})
    resume_with(job_id, Hotdish::Jobs::Resume::Outcome.new(JSON::Any.new(nil))).status.should eq("succeeded")
    Hotdish.db.reader.query_all("SELECT name, size_gb FROM vm_disks WHERE vm_id = ?", vm_id, as: {String, Int64}).should eq([{"data", 10}])
  end

  it "fails a restore as a new vm when the host reported an error" do
    resume_setup
    vm_id = BackupSpecSupport.add_vm("web02", status: "provisioning")
    job_id = resumed_job("restore", vm_id, "web02", {"backup_id" => "7", "mode" => "new"})
    resume_with(job_id, Hotdish::Jobs::Resume::Outcome.new(error: Hotdish::Host::Error.new("checksum mismatch"))).error.should eq("checksum mismatch")
    Hotdish.db.reader.query_one("SELECT status FROM vms WHERE id = ?", vm_id, as: String).should eq("failed")
  end

  it "leaves backups and uploads that are being picked back up alone at boot" do
    resume_setup
    fake = FakeS3.new
    BackupSpecSupport.configure_s3(fake.endpoint)
    vm_id = BackupSpecSupport.add_vm("web01")
    job_id = resumed_job("backup", vm_id, "web01", {"kind" => "manual"})
    backup_id, prefix = running_backup(vm_id, job_id)
    fake.uploads["live"] = {} of Int32 => Bytes
    fake.upload_keys["live"] = "#{prefix}disk.qcow2.zst.age"
    fake.uploads["orphan"] = {} of Int32 => Bytes
    fake.upload_keys["orphan"] = "hotdish/web01/20261130T030405Z-99/disk.qcow2.zst.age"
    Hotdish::Jobs::Resume.hold(job_id)
    Hotdish::Backups.recover_on_boot
    Hotdish::Backups::Store.backup(backup_id).not_nil!.status.should eq("running")
    fake.aborted.should eq(["orphan"])
    fake.close
  end

  it "settles the backup the usual way when the job can't be picked back up" do
    resume_setup
    fake = FakeS3.new
    BackupSpecSupport.configure_s3(fake.endpoint)
    vm_id = BackupSpecSupport.add_vm("web01")
    job_id = resumed_job("backup", vm_id, "web01", {"kind" => "manual"})
    backup_id, prefix = running_backup(vm_id, job_id)
    fake.objects["#{prefix}disk.qcow2.zst.age"] = Bytes.new(10)
    fake.uploads["live"] = {} of Int32 => Bytes
    fake.upload_keys["live"] = "#{prefix}disk.qcow2.zst.age"
    Hotdish::Jobs::Resume.handler?("backup").not_nil!.lost.not_nil!.call(Hotdish::Jobs.find(job_id).not_nil!)
    backup = Hotdish::Backups::Store.backup(backup_id).not_nil!
    backup.status.should eq("failed")
    backup.error.should eq("the panel restarted while this backup was running")
    fake.aborted.should eq(["live"])
    fake.objects.should be_empty
    fake.close
  end
end
