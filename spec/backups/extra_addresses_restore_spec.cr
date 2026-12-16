require "../spec_helper"
require "yaml"
require "../../src/hotdish/backups/service"
require "../../src/hotdish/backups/scheduler"
require "../../src/hotdish/backups/netplan"
require "../../src/hotdish/backups/restore_network"
require "./support/fake_s3"
require "./support/stubs"

private def manifest(extra : String = "{}") : String
  %({"version":1,"hotdish_version":"x","vm_name":"web01","created_at":"2026-01-01T00:00:00Z","ip":"192.168.10.5","image":"ubuntu-24.04","script":null,"disk_object":"disk.qcow2.zst.age","size_bytes":10,"sha256":"#{"0" * 64}","source_disk_virtual_size":100,"source_disk_bytes":50,"compression":"zstd","encryption":"age","age_recipient":"age1","extra":#{extra}})
end

private def backup_of(vm_id : Int64?, extra : String = "{}") : Int64
  backup_id = Hotdish::Backups::Store.insert_backup(1_i64, vm_id, "web01", "manual", "pending-extras")
  Hotdish.db.writer.exec("UPDATE backups SET object_prefix = 'hotdish/web01/20260101T000000Z-1/', status = 'succeeded', manifest = ?, sha256 = ?, size_bytes = 10 WHERE id = ?", manifest(extra), "0" * 64, backup_id)
  backup_id
end

private def restore_new(backup_id : Int64) : Int64
  actor = Hotdish::Audit::Actor.new("josh", "127.0.0.1")
  held = SpecSupport.hold_slots(1_i64)
  job_id = Hotdish::Backups::Service.restore(backup_id, "new", nil, "web01-copy", actor)
  SpecSupport.free_slots(held)
  BackupSpecSupport.wait_idle
  job_id
end

private def network(extra : Array(Hotdish::HostTypes::AddressSpec)) : Hotdish::HostTypes::NetworkSpec
  Hotdish::HostTypes::NetworkSpec.new("br0", "52:54:00:aa:bb:10", "10.77.0.10", 24, "10.77.0.1", ["1.1.1.1"], extra: extra)
end

describe "restoring a vm with extra addresses as a new one" do
  it "gives the copy as many addresses as the source has" do
    BackupSpecSupport.reset
    host = BackupSpecSupport::StubHost.new(1_i64, "local")
    Hotdish::Hosts.register(host)
    BackupSpecSupport.configure_s3
    vm_id = BackupSpecSupport.add_vm("web01")
    Hotdish.db.writer.exec("UPDATE ips SET state = 'used', vm_id = ?, is_primary = 1 WHERE address = '192.168.10.5'", vm_id)
    Hotdish.db.writer.exec("UPDATE ips SET state = 'used', vm_id = ?, is_primary = 0 WHERE address IN ('192.168.10.6', '192.168.10.7')", vm_id)
    job_id = restore_new(backup_of(vm_id))
    job = Hotdish::Jobs.find(job_id).not_nil!
    job.status.should eq("succeeded"), job.log
    request = host.restores.first.network.not_nil!
    request.extra.size.should eq(2)
    copy = Hotdish::VMs::Repo.find_by_name?("web01-copy").not_nil!
    held = Hotdish::VMs::IpPool.addresses_for(copy.id)
    held.size.should eq(3)
    held.map(&.state).uniq.should eq(["used"])
    held.count(&.is_primary).should eq(1)
    (held.map(&.address) & ["192.168.10.5", "192.168.10.6", "192.168.10.7"]).should be_empty
  end

  it "falls back to the counts in the manifest when the source vm is gone" do
    BackupSpecSupport.reset
    host = BackupSpecSupport::StubHost.new(1_i64, "local")
    Hotdish::Hosts.register(host)
    BackupSpecSupport.configure_s3
    job_id = restore_new(backup_of(nil, %({"ipv4_count":"3","ipv6_count":"0"})))
    Hotdish::Jobs.find(job_id).not_nil!.status.should eq("succeeded")
    host.restores.first.network.not_nil!.extra.size.should eq(2)
  end

  it "fails without leaving a half-made vm when the pool can't cover every address" do
    BackupSpecSupport.reset
    host = BackupSpecSupport::StubHost.new(1_i64, "local")
    Hotdish::Hosts.register(host)
    BackupSpecSupport.configure_s3
    backup_id = backup_of(nil, %({"ipv4_count":"300","ipv6_count":"0"}))
    expect_raises(Hotdish::VMs::PoolEmptyError) { restore_new(backup_id) }
    Hotdish::VMs::Repo.find_by_name?("web01-copy").should be_nil
    BackupSpecSupport.held_addresses.should be_empty
  end
end

describe "restore network files with extra addresses" do
  it "writes one default route in netplan when the extras share the gateway" do
    text = Hotdish::Backups::Netplan.render(network([Hotdish::HostTypes::AddressSpec.new("10.77.0.11", 24, "10.77.0.1", ["1.1.1.1"])]))
    eth = YAML.parse(text)["network"]["ethernets"]["hotdish0"]
    eth["addresses"].as_a.map(&.as_s).should eq(["10.77.0.10/24", "10.77.0.11/24"])
    eth["routes"].as_a.size.should eq(1)
    text.should_not contain("routing-policy")
  end

  it "adds a table and a rule in netplan and the keyfile for an extra with its own gateway" do
    spec = network([Hotdish::HostTypes::AddressSpec.new("192.0.2.5", 32, "192.0.2.1", ["1.1.1.1"], true)])
    eth = YAML.parse(Hotdish::Backups::Netplan.render(spec))["network"]["ethernets"]["hotdish0"]
    eth["routes"].as_a.map { |route| {route["via"]?.try(&.as_s), route["table"]?.try(&.as_i)} }.should eq([{"10.77.0.1", nil}, {"192.0.2.1", 101}])
    eth["routing-policy"].as_a.first["from"].as_s.should eq("192.0.2.5/32")
    keyfile = Hotdish::Backups::RestoreNetwork.keyfile(spec)
    keyfile.should contain("gateway=10.77.0.1")
    keyfile.should contain("route1=0.0.0.0/0,192.0.2.1")
    keyfile.should contain("routing-rule1=priority 100 from 192.0.2.5/32 table 101")
    keyfile.should_not contain("route2=")
  end
end

private class RestoreIPv6Host < BackupSpecSupport::StubHost
  def ipv6? : Bool
    true
  end

  def prepare_ipv6(bridge : String, routed : Array(String)) : Nil
  end
end

describe "restoring to a chosen IPv6 address" do
  before_each do
    BackupSpecSupport.reset
    BackupSpecSupport.configure_s3
    Hotdish::VMs::IpPool.add_ipv6_block(1_i64, "2001:db8:5:6::/64", "fe80::1", ["2606:4700:4700::1111"], false, Hotdish::Audit::Actor.system)
  end

  it "uses only the selected address for an IPv6-only backup and filters the copy" do
    host = RestoreIPv6Host.new(1_i64, "local")
    Hotdish::Hosts.register(host)
    backup_id = backup_of(nil, %({"ipv4_count":"0","ipv6_count":"1"}))
    address = "2001:db8:5:6::23"
    id = Hotdish::Backups::Service.restore(backup_id, "new", nil, "v6-copy", Hotdish::Audit::Actor.system, address: address)
    BackupSpecSupport.wait_idle
    Hotdish::Jobs.find(id).try(&.status).should eq "succeeded"
    host.filters.should eq([{"v6-copy", [address]}])
    vm = Hotdish::VMs::Repo.find_by_name?("v6-copy").should_not be_nil
    vm.ip_address.should be_nil
    vm.ipv6_address.should eq address
    vm.notes.should start_with("restored from web01 backup ")
  end

  it "releases the new name when the host cannot restore IPv6" do
    host = BackupSpecSupport::StubHost.new(1_i64, "local")
    Hotdish::Hosts.register(host)
    expect_raises(Hotdish::Backups::Unavailable, host.ipv6_update_message) do
      Hotdish::Backups::Service.restore(backup_of(nil), "new", nil, "v6-copy", Hotdish::Audit::Actor.system, address: "2001:db8:5:6::23")
    end
    Hotdish::VMs::Repo.find_by_name?("v6-copy").should be_nil
    host.restores.should be_empty
  end
end
