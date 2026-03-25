require "../spec_helper"
require "../../src/hotdish/backups/service"
require "../../src/hotdish/backups/scheduler"
require "./support/fake_s3"
require "./support/stubs"

class FailingWithUrlHost < BackupSpecSupport::StubHost
  def restore(request : Hotdish::HostTypes::RestoreRequest, reporter : Hotdish::Jobs::Reporter) : Nil
    super
    url = request.urls.not_nil!.objects["disk.qcow2.zst.age"]
    raise Hotdish::Host::Error.new("couldn't fetch #{url} (signature #{URI.parse(url).query_params["X-Amz-Signature"]})")
  end
end

module CrossHostSupport
  def self.actor : Hotdish::Audit::Actor
    Hotdish::Audit::Actor.new("josh", "127.0.0.1")
  end

  def self.setup(arch : String? = nil) : {BackupSpecSupport::StubHost, BackupSpecSupport::StubHost}
    BackupSpecSupport.reset
    local = BackupSpecSupport::StubHost.new(1_i64, "local")
    Hotdish::Hosts.register(local)
    rack_id = BackupSpecSupport.add_host("rack")
    rack = BackupSpecSupport::StubHost.new(rack_id, "rack")
    rack.arch = arch || image_arch
    Hotdish::Hosts.register(rack)
    BackupSpecSupport.configure_s3
    {local, rack}
  end

  def self.image_arch : String
    Hotdish.db.reader.query_one("SELECT arch FROM images WHERE id = 1", as: String)
  end

  def self.other_arch : String
    image_arch == "amd64" ? "arm64" : "amd64"
  end

  def self.backup(vm_id : Int64) : Int64
    manifest = %({"version":1,"hotdish_version":"x","vm_name":"web01","created_at":"2026-01-01T00:00:00Z","ip":"10.0.0.5","image":"ubuntu-24.04","script":null,"disk_object":"disk.qcow2.zst.age","size_bytes":10,"sha256":"#{"0" * 64}","source_disk_virtual_size":100,"source_disk_bytes":50,"compression":"zstd","encryption":"age","age_recipient":"age1","extra":{}})
    id = Hotdish::Backups::Store.insert_backup(1_i64, vm_id, "web01", "manual", "pending-#{Random::Secure.hex(4)}")
    Hotdish.db.writer.exec("UPDATE backups SET object_prefix = ?, status = 'succeeded', manifest = ?, sha256 = ?, size_bytes = 10 WHERE id = ?", "hotdish/web01/20260101T000000Z-#{id}/", manifest, "0" * 64, id)
    id
  end

  def self.audit_details(action : String) : JSON::Any
    JSON.parse(Hotdish.db.reader.query_one("SELECT details FROM audit_log WHERE action = ? ORDER BY id DESC LIMIT 1", action, as: String))
  end
end

describe "restoring a backup as a new vm on another host" do
  it "sends the restore to the picked host with download links instead of the source's keys" do
    local, rack = CrossHostSupport.setup
    BackupSpecSupport.custom_s3(1_i64, "LOCALKEY", "localsecret", "local-prefix")
    Hotdish.db.writer.exec("UPDATE hosts SET bridge = 'br9' WHERE id = ?", rack.id)
    backup_id = CrossHostSupport.backup(BackupSpecSupport.add_vm("web01"))
    job_id = Hotdish::Backups::Service.restore(backup_id, "new", nil, "web01-copy", CrossHostSupport.actor, rack.id)
    BackupSpecSupport.wait_idle
    local.restores.should be_empty
    rack.restores.size.should eq(1)
    rack.urls_checks.should eq(1)
    request = rack.restores.first
    request.s3.should be_nil
    request.to_json.should_not contain("localsecret")
    request.to_json.should_not contain(%("secret_key"))
    urls = request.urls.not_nil!
    urls.objects.keys.sort.should eq(["disk.qcow2.zst.age", "domain.xml", "manifest.json"])
    urls.objects.each do |name, url|
      url.should start_with("http://127.0.0.1:9/bkt/hotdish/web01/20260101T000000Z-#{backup_id}/#{name}?")
      url.should contain("X-Amz-Credential=LOCALKEY%2F")
      url.should contain("X-Amz-Signature=")
    end
    (urls.expires_at - Time.utc.to_unix).should be_close(6 * 3600, 60)
    network = request.network.not_nil!
    network.bridge.should eq("br9")
    network.address.should start_with("192.168.#{rack.id}0.")
    Hotdish::VMs::IpPool.reserved.first[0].should eq(rack.id)
    Hotdish::VMs::Repo.find_by_name?("web01-copy").not_nil!.host_id.should eq(rack.id)
    job = Hotdish::Jobs.find(job_id).not_nil!
    job.host_id.should eq(rack.id)
    job.status.should eq("succeeded")
    job.log.should_not contain("localsecret")
    job.params.should_not contain("localsecret")
    job.params.should contain(%("target_host":"rack"))
    Hotdish.db.reader.query_one?("SELECT s3_access_key FROM hosts WHERE id = ?", rack.id, as: String?).should be_nil
    details = CrossHostSupport.audit_details("backup.restore")
    details["source_host"].as_s.should eq("local")
    details["target_host"].as_s.should eq("rack")
    Hotdish.db.reader.query_all("SELECT details FROM audit_log", as: String).join.should_not contain("localsecret")
    signatures = urls.objects.values.map { |url| URI.parse(url).query_params["X-Amz-Signature"] }
    stored = [job.log, job.params, Hotdish.db.reader.query_all("SELECT details FROM audit_log", as: String).join]
    stored.each do |text|
      text.should_not contain("X-Amz-")
      signatures.each { |signature| text.should_not contain(signature) }
    end
    job.log.should contain("made download links for the backup, good for 6 hours")
  end

  it "keeps using the host's own keys and no links when restoring on the same host" do
    local, _ = CrossHostSupport.setup
    BackupSpecSupport.custom_s3(1_i64, "LOCALKEY", "localsecret", "local-prefix")
    backup_id = CrossHostSupport.backup(BackupSpecSupport.add_vm("web01"))
    Hotdish::Backups::Service.restore(backup_id, "new", nil, "web01-copy", CrossHostSupport.actor)
    BackupSpecSupport.wait_idle
    request = local.restores.first
    request.urls.should be_nil
    request.s3.not_nil!.access_key.should eq("LOCALKEY")
    local.urls_checks.should eq(0)
  end

  it "refuses before making anything when the target's agent can't use download links" do
    _, rack = CrossHostSupport.setup
    rack.urls_ready = false
    backup_id = CrossHostSupport.backup(BackupSpecSupport.add_vm("web01"))
    expect_raises(Hotdish::Backups::Unavailable, "update rack first, its agent is too old to restore a backup from another host") do
      Hotdish::Backups::Service.restore(backup_id, "new", nil, "web01-copy", CrossHostSupport.actor, rack.id)
    end
    Hotdish::VMs::Repo.find_by_name?("web01-copy").should be_nil
    Hotdish::VMs::IpPool.reserved.should be_empty
    rack.restores.should be_empty
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM jobs WHERE kind = 'restore'", as: Int64).should eq(0)
  end

  it "scrubs download links out of a failed restore's job log and audit row" do
    _, rack = CrossHostSupport.setup
    backup_id = CrossHostSupport.backup(BackupSpecSupport.add_vm("web01"))
    failing = FailingWithUrlHost.new(rack.id, "rack")
    failing.arch = rack.arch
    Hotdish::Hosts.register(failing)
    job_id = Hotdish::Backups::Service.restore(backup_id, "new", nil, "web01-copy", CrossHostSupport.actor, rack.id)
    BackupSpecSupport.wait_idle
    job = Hotdish::Jobs.find(job_id).not_nil!
    job.status.should eq("failed")
    url = failing.restores.first.urls.not_nil!.objects["disk.qcow2.zst.age"]
    signature = URI.parse(url).query_params["X-Amz-Signature"]
    texts = [job.log, job.error.to_s, job.params, Hotdish.db.reader.query_all("SELECT details FROM audit_log", as: String).join]
    texts.each do |text|
      text.should_not contain(signature)
      text.should_not contain("X-Amz-Credential")
    end
    job.error.to_s.should contain("[redacted]")
    CrossHostSupport.audit_details("backup.restored")["error"].as_s.should contain("[redacted]")
    Hotdish::VMs::Repo.find_by_name?("web01-copy").not_nil!.status.should eq("failed")
  end

  it "uses the address that was picked" do
    _, rack = CrossHostSupport.setup
    backup_id = CrossHostSupport.backup(BackupSpecSupport.add_vm("web01"))
    picked = "192.168.#{rack.id}0.77"
    Hotdish::Backups::Service.restore(backup_id, "new", nil, "web01-copy", CrossHostSupport.actor, rack.id, picked)
    BackupSpecSupport.wait_idle
    Hotdish::VMs::IpPool.reserved.first.should eq({rack.id, Hotdish::VMs::Repo.find_by_name?("web01-copy").not_nil!.id, picked})
    rack.restores.first.network.not_nil!.address.should eq(picked)
  end

  it "honours a picked address on the backup's own host too" do
    local, _ = CrossHostSupport.setup
    backup_id = CrossHostSupport.backup(BackupSpecSupport.add_vm("web01"))
    Hotdish::Backups::Service.restore(backup_id, "new", nil, "web01-copy", CrossHostSupport.actor, nil, "192.168.10.200")
    BackupSpecSupport.wait_idle
    local.restores.first.network.not_nil!.address.should eq("192.168.10.200")
  end

  it "drops the new vm row when the picked address isn't on the target host" do
    _, rack = CrossHostSupport.setup
    backup_id = CrossHostSupport.backup(BackupSpecSupport.add_vm("web01"))
    expect_raises(Hotdish::VMs::ValidationError, /not in any subnet/) do
      Hotdish::Backups::Service.restore(backup_id, "new", nil, "web01-copy", CrossHostSupport.actor, rack.id, "192.168.10.5")
    end
    Hotdish::VMs::Repo.find_by_name?("web01-copy").should be_nil
    rack.restores.should be_empty
  end

  it "refuses a host with a different cpu architecture" do
    _, rack = CrossHostSupport.setup(CrossHostSupport.other_arch)
    backup_id = CrossHostSupport.backup(BackupSpecSupport.add_vm("web01"))
    expect_raises(Hotdish::Backups::ValidationError, /built for #{CrossHostSupport.image_arch} but rack runs #{CrossHostSupport.other_arch}/) do
      Hotdish::Backups::Service.restore(backup_id, "new", nil, "web01-copy", CrossHostSupport.actor, rack.id)
    end
    Hotdish::VMs::Repo.find_by_name?("web01-copy").should be_nil
    Hotdish::VMs::IpPool.reserved.should be_empty
  end

  it "falls back to the source host's arch when the image is unknown" do
    _, rack = CrossHostSupport.setup(CrossHostSupport.other_arch)
    vm_id = BackupSpecSupport.add_vm("web01")
    backup_id = CrossHostSupport.backup(vm_id)
    Hotdish.db.writer.exec("DELETE FROM vms WHERE id = ?", vm_id)
    Hotdish.db.writer.exec("UPDATE backups SET manifest = replace(manifest, '\"image\":\"ubuntu-24.04\"', '\"image\":\"gone\"') WHERE id = ?", backup_id)
    Hotdish.db.writer.exec("UPDATE hosts SET arch = ? WHERE id = 1", CrossHostSupport.image_arch)
    expect_raises(Hotdish::Backups::ValidationError, /rack runs #{CrossHostSupport.other_arch}/) do
      Hotdish::Backups::Service.restore(backup_id, "new", nil, "web01-copy", CrossHostSupport.actor, rack.id)
    end
  end

  it "refuses an offline or disconnected target host" do
    _, rack = CrossHostSupport.setup
    rack.online = false
    backup_id = CrossHostSupport.backup(BackupSpecSupport.add_vm("web01"))
    expect_raises(Hotdish::Backups::Unavailable, /rack is offline/) do
      Hotdish::Backups::Service.restore(backup_id, "new", nil, "web01-copy", CrossHostSupport.actor, rack.id)
    end
    Hotdish::Hosts.unregister(rack.id)
    expect_raises(Hotdish::Backups::Unavailable, /isn't connected/) do
      Hotdish::Backups::Service.restore(backup_id, "new", nil, "web01-copy", CrossHostSupport.actor, rack.id)
    end
    expect_raises(Hotdish::Backups::ValidationError, /no host with id 999/) do
      Hotdish::Backups::Service.restore(backup_id, "new", nil, "web01-copy", CrossHostSupport.actor, 999_i64)
    end
    Hotdish::VMs::Repo.find_by_name?("web01-copy").should be_nil
    rack.restores.should be_empty
  end

  it "refuses a host or address on an in place restore" do
    CrossHostSupport.setup
    backup_id = CrossHostSupport.backup(BackupSpecSupport.add_vm("web01"))
    expect_raises(Hotdish::Backups::ValidationError, /only be picked when restoring as a new VM/) do
      Hotdish::Backups::Service.restore(backup_id, "in_place", "web01", nil, CrossHostSupport.actor, 2_i64)
    end
    expect_raises(Hotdish::Backups::ValidationError, /only be picked when restoring as a new VM/) do
      Hotdish::Backups::Service.restore(backup_id, "in_place", "web01", nil, CrossHostSupport.actor, nil, "192.168.10.9")
    end
  end

  it "sets up the vlan on the target host and holds the target host's gate" do
    local, rack = CrossHostSupport.setup
    Hotdish.db.writer.exec("UPDATE hosts SET bridge = 'br9' WHERE id = ?", rack.id)
    backup_id = CrossHostSupport.backup(BackupSpecSupport.add_vm("web01"))
    gate = Hotdish::Backups::Gate.for(rack.id)
    gate.acquire(Hotdish::Jobs::MemoryReporter.new)
    job_id = Hotdish::Backups::Service.restore(backup_id, "new", nil, "web01-copy", CrossHostSupport.actor, rack.id)
    copy_id = Hotdish::VMs::Repo.find_by_name?("web01-copy").not_nil!.id
    subnet_id = Hotdish.db.writer.exec("INSERT INTO subnets (host_id, cidr, gateway, dns, vlan) VALUES (?, '10.9.0.0/29', '10.9.0.1', '[]', 120)", rack.id).last_insert_id
    Hotdish.db.writer.exec("INSERT INTO ips (subnet_id, address, position, state, vm_id, is_primary) VALUES (?, '10.9.0.2', 1, 'reserved', ?, 1)", subnet_id, copy_id)
    rack.restores.should be_empty
    gate.release
    BackupSpecSupport.wait_idle
    local.vlans.should be_empty
    rack.vlans.should eq([{"br9", 120}])
    rack.restores.first.network.not_nil!.bridge.should eq("hdbr120")
    Hotdish::Jobs.find(job_id).not_nil!.log.should contain("vlan 120 goes through bridge hdbr120 on rack")
  end
end
