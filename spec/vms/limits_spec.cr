require "./support/all"

class LimitsHost < VMSpec::StubHost
  getter limit_calls = [] of {String, String, Hotdish::HostTypes::VmLimits}
  property limits_ok : Bool = true
  property shaping : Hotdish::HostTypes::Shaping = Hotdish::HostTypes::Shaping.new

  def sets_vm_limits? : Bool
    limits_ok
  end

  def set_vm_limits(name : String, mac : String, limits : Hotdish::HostTypes::VmLimits) : Nil
    raise Hotdish::Host::Error.new("update the agent on local first, it's too old to set speed limits") unless limits_ok
    limit_calls << {name, mac, limits}
  end
end

private def set_default_limits : Nil
  Hotdish::Settings.set("vm.limit_disk_read_mbps", "50")
  Hotdish::Settings.set("vm.limit_net_out_mbit", "100")
  Hotdish::Settings.set("vm.limit_net_out_burst_mb", "5")
end

private def made_vm(host : VMSpec::StubHost, name : String = "web01") : Hotdish::VMs::VM
  vm, _ = Hotdish::VMs::Service.create(VMSpec.params(name, protect: false), VMSpec.actor)
  VMSpec.wait_idle
  Hotdish::VMs::Repo.find!(vm.id)
end

describe Hotdish::VMs::Limits do
  it "has no limits by default and doesn't send any to the host" do
    host = LimitsHost.new
    VMSpec.setup(host)
    VMSpec.seed_pool
    vm = made_vm(host)
    Hotdish::VMs::Limits.for(vm.id).none?.should be_true
    host.provisioned.first.limits.should be_nil
    Hotdish.db.reader.query_one("SELECT limits FROM vms WHERE id = ?", vm.id, as: String?).should be_nil
  end

  it "gives new VMs the limits from Defaults and records them" do
    host = LimitsHost.new
    VMSpec.setup(host)
    VMSpec.seed_pool
    set_default_limits
    vm = made_vm(host)
    limits = Hotdish::VMs::Limits.for(vm.id)
    limits.disk_read_mbps.should eq(50)
    limits.net_out_mbit.should eq(100)
    limits.net_out_burst_mb.should eq(5)
    host.provisioned.first.limits.should eq(limits)
    created = Hotdish::VMs::CreatedWith.for(vm.id).not_nil!
    created["vm.limit_disk_read_mbps"].should eq("50")
    Hotdish::VMs::CreatedWith::LABELS["vm.limit_net_out_mbit"].should eq("Upload speed limit (Mbit/s)")
  end

  it "refuses to create a VM with limits on a host whose agent can't set them" do
    host = LimitsHost.new
    host.limits_ok = false
    VMSpec.setup(host)
    VMSpec.seed_pool
    set_default_limits
    expect_raises(Hotdish::VMs::Error, /update local first, its agent is too old to set the speed limits/) do
      Hotdish::VMs::Service.create(VMSpec.params("web01"), VMSpec.actor)
    end
    Hotdish::VMs::Repo.find_by_name?("web01").should be_nil
    host.provisioned.should be_empty
  end

  it "changes a VM's limits live, saves them and audits it" do
    host = LimitsHost.new
    VMSpec.setup(host)
    VMSpec.seed_pool
    vm = made_vm(host)
    wanted = Hotdish::HostTypes::VmLimits.new(disk_write_iops: 300, net_in_mbit: 20)
    Hotdish::VMs::Service.set_limits(vm, wanted, VMSpec.actor)
    host.limit_calls.last.should eq({"web01", vm.mac, wanted})
    Hotdish::VMs::Limits.for(vm.id).should eq(wanted)
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM audit_log WHERE action = 'vm.limits' AND result = 'ok'", as: Int64).should eq(1)
    Hotdish::VMs::Service.set_limits(vm, Hotdish::HostTypes::VmLimits.new, VMSpec.actor)
    Hotdish.db.reader.query_one("SELECT limits FROM vms WHERE id = ?", vm.id, as: String?).should be_nil
  end

  it "doesn't save limits the host refused" do
    host = LimitsHost.new
    VMSpec.setup(host)
    VMSpec.seed_pool
    vm = made_vm(host)
    host.limits_ok = false
    expect_raises(Hotdish::VMs::Error, /too old to set speed limits/) do
      Hotdish::VMs::Service.set_limits(vm, Hotdish::HostTypes::VmLimits.new(net_in_mbit: 20), VMSpec.actor)
    end
    Hotdish::VMs::Limits.for(vm.id).none?.should be_true
  end

  it "checks the numbers" do
    expect_raises(Hotdish::VMs::ValidationError, /download speed before setting a download burst/) do
      Hotdish::VMs::Limits.validate!(Hotdish::HostTypes::VmLimits.new(net_in_burst_mb: 5))
    end
    expect_raises(Hotdish::VMs::ValidationError, /Disk reads can't be more than 1000000/) do
      Hotdish::VMs::Limits.validate!(Hotdish::HostTypes::VmLimits.new(disk_read_iops: 2_000_000))
    end
    expect_raises(Hotdish::VMs::ValidationError, /can't be negative/) do
      Hotdish::VMs::Limits.validate!(Hotdish::HostTypes::VmLimits.new(net_out_mbit: -1))
    end
  end

  it "describes limits in plain words" do
    Hotdish::VMs::Limits.summary(Hotdish::HostTypes::VmLimits.new).should eq("None")
    text = Hotdish::VMs::Limits.summary(Hotdish::HostTypes::VmLimits.new(disk_read_mbps: 50, disk_write_iops: 500, net_in_mbit: 100, net_in_burst_mb: 10))
    text.should eq("Disk reads up to 50 MB/s, 500 disk writes per second, downloads up to 100 Mbit/s after a 10 MB burst")
  end

  it "copies limits to a restored VM and puts them back on the domain" do
    host = LimitsHost.new
    VMSpec.setup(host)
    VMSpec.seed_pool
    source = made_vm(host, "web01")
    copy = made_vm(host, "web02")
    wanted = Hotdish::HostTypes::VmLimits.new(net_out_mbit: 40)
    Hotdish::VMs::Limits.save(source.id, wanted)
    Hotdish::VMs::Limits.copy(source.id, copy.id)
    reporter = Hotdish::Jobs::MemoryReporter.new
    Hotdish::VMs::Limits.reapply(host, copy.id, reporter)
    host.limit_calls.last.should eq({"web02", copy.mac, wanted})
    reporter.lines.join("\n").should contain("set web02's speed limits: uploads up to 40 Mbit/s")
  end

  it "logs instead of failing a restore when the host can't set limits" do
    host = LimitsHost.new
    VMSpec.setup(host)
    VMSpec.seed_pool
    vm = made_vm(host)
    Hotdish::VMs::Limits.save(vm.id, Hotdish::HostTypes::VmLimits.new(net_out_mbit: 40))
    host.limits_ok = false
    reporter = Hotdish::Jobs::MemoryReporter.new
    Hotdish::VMs::Limits.reapply(host, vm.id, reporter)
    reporter.lines.join("\n").should contain("couldn't set web01's speed limits on local")
  end
end

describe "the watchdog default" do
  it "leaves the watchdog off unless Defaults turns it on, and records the choice" do
    host = LimitsHost.new
    VMSpec.setup(host)
    VMSpec.seed_pool
    first = made_vm(host, "web01")
    host.provisioned.last.watchdog.should be_false
    Hotdish::VMs::CreatedWith.for(first.id).not_nil!["vm.watchdog"].should eq("false")
    Hotdish::Settings.set("vm.watchdog", "true")
    second = made_vm(host, "web02")
    host.provisioned.last.watchdog.should be_true
    Hotdish::VMs::CreatedWith.for(second.id).not_nil!["vm.watchdog"].should eq("true")
    Hotdish::VMs::CreatedWith::LABELS["vm.watchdog"].should eq("Restart the VM if it freezes")
  end
end

describe "the cpu mode default" do
  it "gives new VMs host-model unless Defaults picks host-passthrough, and records the choice" do
    host = LimitsHost.new
    VMSpec.setup(host)
    VMSpec.seed_pool
    first = made_vm(host, "web01")
    host.provisioned.last.cpu_mode.should eq("host-model")
    Hotdish::VMs::CreatedWith.for(first.id).not_nil!["vm.cpu_mode"].should eq("host-model")
    Hotdish::Settings.set("vm.cpu_mode", "host-passthrough")
    second = made_vm(host, "web02")
    host.provisioned.last.cpu_mode.should eq("host-passthrough")
    Hotdish::VMs::CreatedWith.for(second.id).not_nil!["vm.cpu_mode"].should eq("host-passthrough")
  end
end

describe "speed limits on a server whose kernel can't limit uploads" do
  no_uploads = Hotdish::HostTypes::Shaping.new(inbound: true, outbound: false, missing: ["act_police"])

  it "refuses to create a VM with an upload limit from Defaults" do
    host = LimitsHost.new
    host.shaping = no_uploads
    VMSpec.setup(host)
    VMSpec.seed_pool
    set_default_limits
    expect_raises(Hotdish::VMs::Error, "local can't limit upload speed, its kernel is missing act_police. Set that speed limit to 0 under Defaults, Speed limits for new VMs, or add those kernel modules on local") do
      Hotdish::VMs::Service.create(VMSpec.params("web01"), VMSpec.actor)
    end
    host.provisioned.should be_empty
  end

  it "refuses an upload limit but still takes a download limit" do
    host = LimitsHost.new
    VMSpec.setup(host)
    VMSpec.seed_pool
    vm = made_vm(host)
    host.shaping = no_uploads
    expect_raises(Hotdish::VMs::Error, /can't limit upload speed.*Set that speed limit to 0. Disk limits still work/) do
      Hotdish::VMs::Service.set_limits(vm, Hotdish::HostTypes::VmLimits.new(net_out_mbit: 20), VMSpec.actor)
    end
    host.limit_calls.should be_empty
    Hotdish::VMs::Limits.for(vm.id).none?.should be_true
    Hotdish::VMs::Service.set_limits(vm, Hotdish::HostTypes::VmLimits.new(net_in_mbit: 20), VMSpec.actor)
    Hotdish::VMs::Limits.for(vm.id).net_in_mbit.should eq(20)
  end

  it "drops the upload limit after a restore or move there, keeps the rest and says so" do
    host = LimitsHost.new
    VMSpec.setup(host)
    VMSpec.seed_pool
    vm = made_vm(host)
    Hotdish::VMs::Limits.save(vm.id, Hotdish::HostTypes::VmLimits.new(disk_read_mbps: 50, net_in_mbit: 30, net_out_mbit: 40, net_out_burst_mb: 5))
    host.shaping = no_uploads
    reporter = Hotdish::Jobs::MemoryReporter.new
    Hotdish::VMs::Limits.reapply(host, vm.id, reporter)
    kept = Hotdish::HostTypes::VmLimits.new(disk_read_mbps: 50, net_in_mbit: 30)
    Hotdish::VMs::Limits.for(vm.id).should eq(kept)
    host.limit_calls.last.should eq({"web01", vm.mac, kept})
    reporter.lines.first.should eq("dropped web01's network speed limits: local can't limit upload speed, its kernel is missing act_police. The disk limits are kept")
  end
end
