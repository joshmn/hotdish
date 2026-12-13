require "./support/all"

module ReservationsSpec
  alias Pool = Hotdish::VMs::IpPool

  def self.vm(host : VMSpec::StubHost) : Int64
    id = Hotdish.db.writer.exec(
      "INSERT INTO vms (host_id, name, mac, image_id, vcpus, ram_mb, disk_gb, status) VALUES (1, 'web01', '52:54:00:aa:bb:01', 1, 2, 2048, 20, 'ready')"
    ).last_insert_id
    host.add_domain("web01")
    id
  end

  def self.job(vm_id : Int64, kind : String, params : Hash(String, String), status : String = "failed") : Nil
    Hotdish.db.writer.exec("INSERT INTO jobs (host_id, vm_id, vm_name, kind, status, params, actor) VALUES (1, ?, 'web01', ?, ?, ?, 'josh')", vm_id, kind, status, params.to_json)
  end

  def self.show(host : VMSpec::StubHost, *addresses : String) : Nil
    host.interfaces["web01"] = [Hotdish::HostTypes::GuestInterface.new("eth0", nil, addresses.to_a.map { |entry| "#{entry}/28" })]
  end

  def self.state(address : Pool::Address) : String
    Pool.find_by_id?(address.id).not_nil!.state
  end

  def self.setup : {VMSpec::StubHost, Int64, Pool::Address, Pool::Address}
    host = VMSpec.setup
    VMSpec.seed_pool
    id = vm(host)
    old = Pool.reserve(1_i64, id)
    Pool.mark_used(old.id)
    {host, id, old, Pool.reserve(1_i64, id, nil, false)}
  end
end

describe Hotdish::VMs::Reservations do
  it "waits for the guest agent, then releases an address the VM never got" do
    host, _, old, pending = ReservationsSpec.setup
    Hotdish::VMs::Reservations.sweep
    ReservationsSpec.state(pending).should eq("reserved")
    ReservationsSpec.show(host, old.address)
    Hotdish::VMs::Reservations.sweep
    ReservationsSpec.state(pending).should eq("free")
    ReservationsSpec.state(old).should eq("used")
  end

  it "finishes an address change the guest already made" do
    host, id, old, pending = ReservationsSpec.setup
    ReservationsSpec.job(id, "vm.change_ip", {"from" => old.address, "to" => pending.address})
    ReservationsSpec.show(host, pending.address)
    Hotdish::VMs::Reservations.sweep
    ReservationsSpec.state(old).should eq("free")
    ReservationsSpec.state(pending).should eq("used")
    ReservationsSpec::Pool.find_by_id?(pending.id).not_nil!.is_primary.should be_true
    host.filters.map(&.[2]).should eq([[pending.address]])
  end

  it "keeps both addresses when an extra one was being added" do
    host, id, old, pending = ReservationsSpec.setup
    ReservationsSpec.job(id, "vm.add_ip", {"address" => pending.address})
    ReservationsSpec.show(host, old.address, pending.address)
    Hotdish::VMs::Reservations.sweep
    ReservationsSpec.state(old).should eq("used")
    ReservationsSpec.state(pending).should eq("used")
  end

  it "keeps the only address of an imported VM and leaves its traffic filter alone" do
    host = VMSpec.setup
    VMSpec.seed_pool
    id = ReservationsSpec.vm(host)
    Hotdish.db.writer.exec("UPDATE vms SET origin = 'imported', network_managed = 0 WHERE id = ?", id)
    only = ReservationsSpec::Pool.reserve(1_i64, id)
    ReservationsSpec.show(host, only.address)
    Hotdish::VMs::Reservations.sweep
    ReservationsSpec.state(only).should eq("used")
    host.filters.should be_empty
  end

  it "keeps the only address of an imported VM whose network Hot Dish runs" do
    host = VMSpec.setup
    VMSpec.seed_pool
    id = ReservationsSpec.vm(host)
    Hotdish.db.writer.exec("UPDATE vms SET origin = 'imported', network_managed = 1 WHERE id = ?", id)
    only = ReservationsSpec::Pool.reserve(1_i64, id)
    ReservationsSpec.show(host, only.address)
    Hotdish::VMs::Reservations.sweep
    ReservationsSpec.state(only).should eq("used")
    ReservationsSpec::Pool.find_by_id?(only.id).not_nil!.is_primary.should be_true
    host.filters.map(&.[2]).should eq([[only.address]])
    ReservationsSpec::Pool.reserved_for(id).should be_nil
  end

  it "leaves the address alone when the guest shows neither, or while a job has the VM" do
    host, id, old, pending = ReservationsSpec.setup
    ReservationsSpec.show(host, "192.0.2.9")
    Hotdish::VMs::Reservations.sweep
    ReservationsSpec.state(pending).should eq("reserved")
    ReservationsSpec.show(host, old.address)
    Hotdish::VMs::Locks.claim(1_i64, "web01")
    Hotdish::VMs::Reservations.sweep
    Hotdish::VMs::Locks.release(1_i64, "web01")
    ReservationsSpec.state(pending).should eq("reserved")
    ReservationsSpec.job(id, "vm.change_ip", {} of String => String, "running")
    Hotdish::VMs::Reservations.sweep
    ReservationsSpec.state(pending).should eq("reserved")
  end
end
