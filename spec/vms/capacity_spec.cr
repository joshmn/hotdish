require "./support/all"

GIB = 1024_i64 * 1024 * 1024

private def cap(total_mb : Int64 = 16384_i64, allocated_mb : Int64 = 0_i64, cpus : Int32 = 4, vcpus : Int32 = 0, disk_total : Int64 = 1000_i64 * GIB, disk_free : Int64 = 500_i64 * GIB, scratch : Int64 = 100_i64 * GIB, virtual : Int64 = 0_i64) : Hotdish::HostTypes::Capacity
  Hotdish::HostTypes::Capacity.new("/var/lib/hotdish/host", disk_total, disk_free, virtual, total_mb, allocated_mb, cpus, vcpus, scratch)
end

describe Hotdish::VMs::Capacity do
  it "accepts a VM that fits everywhere" do
    Hotdish::VMs::Capacity.evaluate(cap, 2, 2048_i64, 20_i64).should be_empty
  end

  it "allows RAM up to exactly the limit and refuses one megabyte more" do
    limit = 16384_i64 - 2048
    Hotdish::VMs::Capacity.evaluate(cap(allocated_mb: limit - 1024), 1, 1024_i64, 0_i64).should be_empty
    reasons = Hotdish::VMs::Capacity.evaluate(cap(allocated_mb: limit - 1024), 1, 1025_i64, 0_i64)
    reasons.size.should eq(1)
    reasons.first.should contain("RAM")
  end

  it "applies the RAM overcommit ratio" do
    Hotdish::Settings.set("capacity.ram_overcommit", "2.0")
    Hotdish::VMs::Capacity.evaluate(cap(allocated_mb: 20000_i64), 1, 8000_i64, 0_i64).should be_empty
    Hotdish::VMs::Capacity.evaluate(cap(allocated_mb: 20000_i64), 1, 8769_i64, 0_i64).should_not be_empty
  end

  it "limits vCPUs by the ratio" do
    Hotdish::VMs::Capacity.evaluate(cap(cpus: 4, vcpus: 10), 6, 0_i64, 0_i64).should be_empty
    reasons = Hotdish::VMs::Capacity.evaluate(cap(cpus: 4, vcpus: 10), 7, 0_i64, 0_i64)
    reasons.first.should contain("vCPUs")
  end

  it "counts allocated virtual disk against total minus the free floor, times the overcommit" do
    total = 1000_i64 * GIB
    Hotdish::VMs::Capacity.evaluate(cap(disk_total: total, virtual: 200_i64 * GIB), 0, 0_i64, 1150_i64).should be_empty
    reasons = Hotdish::VMs::Capacity.evaluate(cap(disk_total: total, virtual: 200_i64 * GIB), 0, 0_i64, 1151_i64)
    reasons.first.should contain("disk")
  end

  it "hands out more disk as the overcommit goes up" do
    total = 1000_i64 * GIB
    Hotdish::Settings.set("capacity.disk_overcommit", "1.0")
    Hotdish::VMs::Capacity.evaluate(cap(disk_total: total), 0, 0_i64, 1000_i64).should_not be_empty
    Hotdish::Settings.set("capacity.disk_overcommit", "3.0")
    Hotdish::VMs::Capacity.evaluate(cap(disk_total: total), 0, 0_i64, 2700_i64).should be_empty
    Hotdish::VMs::Capacity.evaluate(cap(disk_total: total), 0, 0_i64, 2701_i64).should_not be_empty
  end

  it "exposes the limits the checks use" do
    c = cap(total_mb: 16384_i64, cpus: 8, disk_total: 1000_i64 * GIB)
    Hotdish::VMs::Capacity.ram_limit_mb(c).should eq(16384_i64 - 2048)
    Hotdish::VMs::Capacity.vcpu_limit(c).should eq(32)
    Hotdish::VMs::Capacity.disk_limit_bytes(c).should eq(1350_i64 * GIB)
  end

  it "allows landing exactly on the limit" do
    Hotdish::Settings.set("capacity.disk_overcommit", "1.0")
    total = 1000_i64 * GIB
    Hotdish::VMs::Capacity.evaluate(cap(disk_total: total), 0, 0_i64, 900_i64).should be_empty
    Hotdish::VMs::Capacity.evaluate(cap(disk_total: total), 0, 0_i64, 901_i64).should_not be_empty
  end

  it "checks scratch space" do
    Hotdish::VMs::Capacity.evaluate(cap(scratch: 10_i64 * GIB), 0, 0_i64, 0_i64, 10_i64 * GIB).should be_empty
    reasons = Hotdish::VMs::Capacity.evaluate(cap(scratch: 10_i64 * GIB), 0, 0_i64, 0_i64, 10_i64 * GIB + 1)
    reasons.first.should contain("scratch")
  end

  it "reports every failing dimension" do
    reasons = Hotdish::VMs::Capacity.evaluate(cap(total_mb: 4096_i64, cpus: 1, virtual: 1300_i64 * GIB), 8, 8192_i64, 100_i64)
    reasons.size.should eq(3)
  end

  it "counts VMs that are still provisioning without a uuid" do
    VMSpec.setup
    Hotdish.db.writer.exec("INSERT INTO vms (host_id, name, mac, image_id, vcpus, ram_mb, disk_gb, status) VALUES (1, 'queued', '52:54:00:00:00:01', 1, 6, 10000, 300, 'provisioning')")
    Hotdish.db.writer.exec("INSERT INTO vms (host_id, name, mac, image_id, vcpus, ram_mb, disk_gb, status, uuid) VALUES (1, 'started', '52:54:00:00:00:02', 1, 6, 10000, 300, 'provisioning', 'abc')")
    Hotdish.db.writer.exec("INSERT INTO vms (host_id, name, mac, image_id, vcpus, ram_mb, disk_gb, status) VALUES (1, 'other', '52:54:00:00:00:03', 1, 6, 10000, 300, 'ready')")
    pending = Hotdish::VMs::Capacity.pending(1_i64)
    {pending.vcpus, pending.ram_mb, pending.disk_gb}.should eq({6, 10000_i64, 300_i64})
    host = VMSpec::StubHost.new(total_mb: 16384_i64)
    Hotdish::VMs::Capacity.check(host, 1, 4000_i64, 5_i64).should be_empty
    Hotdish::VMs::Capacity.check(host, 1, 4400_i64, 5_i64).first.should contain("RAM")
  end

  it "counts a VM still moving into the host until it has switched over" do
    VMSpec.setup
    Hotdish.db.writer.exec("INSERT INTO hosts (id, name, kind, status, address) VALUES (2, 'rack', 'remote', 'online', '198.51.100.20')")
    Hotdish.db.writer.exec("INSERT INTO vms (host_id, name, mac, image_id, vcpus, ram_mb, disk_gb, status) VALUES (2, 'mover', '52:54:00:00:00:04', 1, 4, 8000, 50, 'ready')")
    vm_id = Hotdish.db.reader.query_one("SELECT id FROM vms WHERE name = 'mover'", as: Int64)
    Hotdish.db.writer.exec("INSERT INTO vm_disks (vm_id, name, target, size_gb) VALUES (?, 'data', 'vdb', 30)", vm_id)
    Hotdish.db.writer.exec("INSERT INTO vm_moves (vm_id, vm_name, source_host_id, target_host_id) VALUES (?, 'mover', 2, 1)", vm_id)
    pending = Hotdish::VMs::Capacity.pending(1_i64)
    {pending.vcpus, pending.ram_mb, pending.disk_gb}.should eq({4, 8000_i64, 80_i64})
    Hotdish::VMs::Capacity.pending(2_i64).vcpus.should eq(0)
    host = VMSpec::StubHost.new(total_mb: 16384_i64)
    Hotdish::VMs::Capacity.check(host, 1, 7000_i64, 5_i64).first.should contain("RAM")
    Hotdish.db.writer.exec("UPDATE vm_moves SET state = 'failed'")
    Hotdish::VMs::Capacity.check(host, 1, 7000_i64, 5_i64).should be_empty
  end

  it "makes a resize wait while another change holds the host's room" do
    host = VMSpec.setup
    VMSpec.seed_pool
    vm, _ = Hotdish::VMs::Service.create(VMSpec.params("web01", protect: false), VMSpec.actor)
    VMSpec.wait_idle
    done = Channel(Nil).new
    Hotdish::VMs::Capacity.lock.synchronize do
      spawn do
        Hotdish::VMs::Service.resize(Hotdish::VMs::Repo.find!(vm.id), 4, nil, nil, false, VMSpec.actor)
        done.send(nil)
      end
      sleep 50.milliseconds
      host.resources.should be_empty
    end
    done.receive
    host.resources.should eq([{"web01", 4, nil}])
  end

  it "reads capacity from the host" do
    host = VMSpec::StubHost.new(total_mb: 4096_i64)
    Hotdish::VMs::Capacity.check(host, 1, 1024_i64, 10_i64).should be_empty
    Hotdish::VMs::Capacity.check(host, 1, 4096_i64, 10_i64).should_not be_empty
  end
end
