require "./support/all"

GIB = 1024_i64 * 1024 * 1024

private def cap(total_mb : Int64 = 16384_i64, allocated_mb : Int64 = 0_i64, cpus : Int32 = 4, vcpus : Int32 = 0, disk_total : Int64 = 1000_i64 * GIB, disk_free : Int64 = 500_i64 * GIB, scratch : Int64 = 100_i64 * GIB) : Hotdish::HostTypes::Capacity
  Hotdish::HostTypes::Capacity.new("/var/lib/hotdish/host", disk_total, disk_free, 0_i64, total_mb, allocated_mb, cpus, vcpus, scratch)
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

  it "keeps the minimum free disk percentage after counting overcommit" do
    total = 1000_i64 * GIB
    free = 300_i64 * GIB
    Hotdish::VMs::Capacity.evaluate(cap(disk_total: total, disk_free: free), 0, 0_i64, 133_i64).should be_empty
    reasons = Hotdish::VMs::Capacity.evaluate(cap(disk_total: total, disk_free: free), 0, 0_i64, 134_i64)
    reasons.first.should contain("disk")
  end

  it "allows landing exactly on the minimum free line" do
    Hotdish::Settings.set("capacity.disk_overcommit", "1.0")
    total = 1000_i64 * GIB
    Hotdish::VMs::Capacity.evaluate(cap(disk_total: total, disk_free: 200_i64 * GIB), 0, 0_i64, 100_i64).should be_empty
    Hotdish::VMs::Capacity.evaluate(cap(disk_total: total, disk_free: 200_i64 * GIB), 0, 0_i64, 101_i64).should_not be_empty
  end

  it "checks scratch space" do
    Hotdish::VMs::Capacity.evaluate(cap(scratch: 10_i64 * GIB), 0, 0_i64, 0_i64, 10_i64 * GIB).should be_empty
    reasons = Hotdish::VMs::Capacity.evaluate(cap(scratch: 10_i64 * GIB), 0, 0_i64, 0_i64, 10_i64 * GIB + 1)
    reasons.first.should contain("scratch")
  end

  it "reports every failing dimension" do
    reasons = Hotdish::VMs::Capacity.evaluate(cap(total_mb: 4096_i64, cpus: 1, disk_free: 10_i64 * GIB), 8, 8192_i64, 100_i64)
    reasons.size.should eq(3)
  end

  it "reads capacity from the host" do
    host = VMSpec::StubHost.new(total_mb: 4096_i64)
    Hotdish::VMs::Capacity.check(host, 1, 1024_i64, 10_i64).should be_empty
    Hotdish::VMs::Capacity.check(host, 1, 4096_i64, 10_i64).should_not be_empty
  end
end
