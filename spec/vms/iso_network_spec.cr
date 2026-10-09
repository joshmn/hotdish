require "./support/all"
require "../../src/hotdish/isos"
require "../../src/hotdish/vms/iso_installs"

class IsoLimitsHost < VMSpec::StubHost
  getter limit_calls = [] of {String, String, Hotdish::HostTypes::VmLimits}
  property limits_ok : Bool = true
  property shaping : Hotdish::HostTypes::Shaping = Hotdish::HostTypes::Shaping.new

  def sets_vm_limits? : Bool
    limits_ok
  end

  def set_vm_limits(name : String, mac : String, limits : Hotdish::HostTypes::VmLimits) : Nil
    @calls << "set_vm_limits #{name}"
    limit_calls << {name, mac, limits}
  end
end

private def iso_on(host : VMSpec::StubHost) : Hotdish::Isos::Iso
  host.iso_files["debian.iso"] = 1000_i64
  Hotdish::Isos.listing(host)
  Hotdish::Isos::Repo.find_by_name?(host.id, "debian.iso").not_nil!
end

private def iso_vm_params(iso : Hotdish::Isos::Iso) : Hotdish::VMs::IsoInstalls::Params
  Hotdish::VMs::IsoInstalls::Params.new(name: "inst01", iso_id: iso.id, vcpus: 2, ram_mb: 4096_i64, disk_gb: 40_i64, protected: false)
end

describe "VMs installed from an ISO" do
  it "get an IPv6 address from the server's block and send it to the host" do
    host = VMSpec.setup(IsoLimitsHost.new)
    host.features << "iso_ipv6"
    VMSpec.seed_pool
    VMSpec.seed_ipv6
    vm, _ = Hotdish::VMs::IsoInstalls.create(iso_vm_params(iso_on(host)), VMSpec.actor)
    VMSpec.wait_idle
    v6 = Hotdish::VMs::IpPool.ipv6_for(vm.id).not_nil!
    v6.address.should start_with("2001:db8:5:6:")
    v6.prefix.should eq(64)
    spec = host.iso_installs.first
    spec.network.ipv6.not_nil!.address.should eq(v6.address)
    spec.network.ipv6.not_nil!.gateway.should eq("fe80::1")
    spec.network.addresses.should eq([vm.ip_address, v6.address])
    Hotdish::VMs::Repo.find!(vm.id).status.should eq("ready")
    details = Hotdish.db.reader.query_one("SELECT details FROM audit_log WHERE action = 'vm.create' AND result = 'ok'", as: String)
    JSON.parse(details)["ipv6"].as_s.should eq(v6.address)
  end

  it "routes a routed IPv6 address on the host first" do
    host = VMSpec.setup(IsoLimitsHost.new)
    host.features << "iso_ipv6"
    VMSpec.seed_pool
    VMSpec.seed_ipv6(gateway: "2001:db8:5:6::1", routed: true)
    vm, _ = Hotdish::VMs::IsoInstalls.create(iso_vm_params(iso_on(host)), VMSpec.actor)
    VMSpec.wait_idle
    v6 = Hotdish::VMs::IpPool.ipv6_for(vm.id).not_nil!
    host.calls.index { |call| call.starts_with?("prepare_ipv6") && call.includes?(v6.address) }.not_nil!.should be < host.calls.index("provision_iso inst01").not_nil!
  end

  it "stay IPv4 only on a server without a block, or whose agent is too old, and say why" do
    host = VMSpec.setup(IsoLimitsHost.new)
    VMSpec.seed_pool
    VMSpec.seed_ipv6
    vm, job_id = Hotdish::VMs::IsoInstalls.create(iso_vm_params(iso_on(host)), VMSpec.actor)
    VMSpec.wait_idle
    Hotdish::VMs::IpPool.ipv6_for(vm.id).should be_nil
    host.iso_installs.first.network.ipv6.should be_nil
    Hotdish::Jobs.find(job_id).not_nil!.log.should contain("its agent is too old to give ISO-installed VMs an IPv6 address")
  end

  it "start with the speed limits from Defaults, like other VMs" do
    host = VMSpec.setup(IsoLimitsHost.new)
    VMSpec.seed_pool
    Hotdish::Settings.set("vm.limit_disk_write_mbps", "80")
    Hotdish::Settings.set("vm.limit_net_in_mbit", "200")
    vm, _ = Hotdish::VMs::IsoInstalls.create(iso_vm_params(iso_on(host)), VMSpec.actor)
    VMSpec.wait_idle
    limits = Hotdish::VMs::Limits.for(vm.id)
    limits.disk_write_mbps.should eq(80)
    limits.net_in_mbit.should eq(200)
    host.limit_calls.should eq([{"inst01", vm.mac, limits}])
    host.calls.index("set_vm_limits inst01").not_nil!.should be > host.calls.index("provision_iso inst01").not_nil!
    Hotdish::VMs::Repo.find!(vm.id).status.should eq("ready")
  end

  it "don't set any limits when Defaults has none" do
    host = VMSpec.setup(IsoLimitsHost.new)
    VMSpec.seed_pool
    vm, _ = Hotdish::VMs::IsoInstalls.create(iso_vm_params(iso_on(host)), VMSpec.actor)
    VMSpec.wait_idle
    host.limit_calls.should be_empty
    Hotdish::VMs::Limits.for(vm.id).none?.should be_true
  end

  it "are refused when a limit from Defaults can't be enforced on the server" do
    host = VMSpec.setup(IsoLimitsHost.new)
    host.shaping = Hotdish::HostTypes::Shaping.new(inbound: true, outbound: false, missing: ["act_police"])
    VMSpec.seed_pool
    Hotdish::Settings.set("vm.limit_net_out_mbit", "100")
    expect_raises(Hotdish::VMs::Error, /can't limit upload speed, its kernel is missing act_police/) do
      Hotdish::VMs::IsoInstalls.create(iso_vm_params(iso_on(host)), VMSpec.actor)
    end
    host.iso_installs.should be_empty
    Hotdish.db.reader.scalar("SELECT COUNT(*) FROM vms").should eq(0)
  end

  it "are refused when the server's agent can't set the limits from Defaults" do
    host = VMSpec.setup(IsoLimitsHost.new)
    host.limits_ok = false
    VMSpec.seed_pool
    Hotdish::Settings.set("vm.limit_net_out_mbit", "100")
    expect_raises(Hotdish::VMs::Error, /too old to set the speed limits/) do
      Hotdish::VMs::IsoInstalls.create(iso_vm_params(iso_on(host)), VMSpec.actor)
    end
    Hotdish.db.reader.scalar("SELECT COUNT(*) FROM vms").should eq(0)
  end
end
