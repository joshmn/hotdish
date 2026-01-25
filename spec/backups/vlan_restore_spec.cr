require "../spec_helper"
require "../../src/hotdish/backups/service"
require "../../src/hotdish/backups/scheduler"
require "./support/fake_s3"
require "./support/stubs"

describe "restoring as a new vm onto a vlan address" do
  it "puts the new vm on the vlan bridge" do
    BackupSpecSupport.reset
    host = BackupSpecSupport::StubHost.new(1_i64, "local")
    Hotdish::Hosts.register(host)
    BackupSpecSupport.configure_s3
    Hotdish::Settings.set("host.bridge", "br7")
    actor = Hotdish::Audit::Actor.new("josh", "127.0.0.1")
    vm_id = BackupSpecSupport.add_vm("web01")
    manifest = %({"version":1,"hotdish_version":"x","vm_name":"web01","created_at":"2026-01-01T00:00:00Z","ip":"10.0.0.5","image":"ubuntu-24.04","script":null,"disk_object":"disk.qcow2.zst.age","size_bytes":10,"sha256":"#{"0" * 64}","source_disk_virtual_size":100,"source_disk_bytes":50,"compression":"zstd","encryption":"age","age_recipient":"age1","extra":{}})
    backup_id = Hotdish::Backups::Store.insert_backup(1_i64, vm_id, "web01", "manual", "pending-vlan")
    Hotdish.db.writer.exec("UPDATE backups SET object_prefix = 'hotdish/web01/20260101T000000Z-1/', status = 'succeeded', manifest = ?, sha256 = ?, size_bytes = 10 WHERE id = ?", manifest, "0" * 64, backup_id)
    gate = Hotdish::Backups::Gate.for(1_i64)
    gate.acquire(Hotdish::Jobs::MemoryReporter.new)
    job_id = Hotdish::Backups::Service.restore(backup_id, "new", nil, "web01-copy", actor)
    copy_id = Hotdish::VMs::Repo.find_by_name?("web01-copy").not_nil!.id
    subnet_id = Hotdish.db.writer.exec("INSERT INTO subnets (host_id, cidr, gateway, dns, vlan) VALUES (1, '10.9.0.0/29', '10.9.0.1', '[]', 120)").last_insert_id
    Hotdish.db.writer.exec("INSERT INTO ips (subnet_id, address, position, state, vm_id, is_primary) VALUES (?, '10.9.0.2', 1, 'reserved', ?, 1)", subnet_id, copy_id)
    gate.release
    BackupSpecSupport.wait_idle
    host.vlans.should eq([{"br7", 120}])
    host.restores.first.network.not_nil!.bridge.should eq("hdbr120")
    Hotdish::Jobs.find(job_id).not_nil!.log.should contain("vlan 120 goes through bridge hdbr120")
    Hotdish::VMs::Vlans.set_up(1_i64).should eq([120])
  end
end
