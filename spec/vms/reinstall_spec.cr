require "./support/all"
require "../../src/hotdish/private_networks/repo"

class ReinstallHost < VMSpec::StubHost
  property snapshots = [] of String
  property snapshot_delete_error : String? = nil
  property config : VmConfig? = nil
  getter config_changes = [] of VmConfigChange

  def vm_config(name : String) : VmConfig
    @config || raise Hotdish::Host::Error.new("no settings to read")
  end

  def change_vm_config(name : String, change : VmConfigChange) : VmConfig
    @config_changes << change
    vm_config(name)
  end

  getter attached = [] of {String, String, String}
  getter ensured = [] of String

  def list_snapshots(name : String) : Array(SnapshotInfo)
    @snapshots.map { |snapshot| SnapshotInfo.new(snapshot, "", 0_i64, "running", 0_i64) }
  end

  def delete_all_snapshots(name : String, reporter : Hotdish::Jobs::Reporter) : Nil
    @calls << "delete_all_snapshots #{name}"
    if message = @snapshot_delete_error
      raise Hotdish::Host::Error.new(message)
    end
    @snapshots.clear
  end

  def remove_domain_keeping_data_disks(name : String) : Nil
    @calls << "remove_domain_keeping_data_disks #{name}"
    @removed << name
    @domains.delete(name)
  end

  def ensure_private_network(key : String) : Nil
    @ensured << key
  end

  def attach_private_nic(name : String, key : String, mac : String) : Nil
    @calls << "attach_private_nic #{name} #{key}"
    @attached << {name, key, mac}
  end
end

class NumaDroppingHost < ReinstallHost
  property after_provision : VmConfig? = nil

  def provision(spec : ProvisionSpec, reporter : Hotdish::Jobs::Reporter) : String
    uuid = super
    @after_provision.try { |config| self.config = config }
    uuid
  end
end

private def make_vm(host : VMSpec::StubHost, protect : Bool = false, script_ids : Array(Int64) = [] of Int64, baseline : Bool = true) : Hotdish::VMs::VM
  vm, _ = Hotdish::VMs::Service.create(VMSpec.params("web01", protect: protect, script_ids: script_ids, baseline: baseline), VMSpec.actor)
  VMSpec.wait_idle
  host.calls.clear
  host.provisioned.clear
  host.filters.clear
  Hotdish::VMs::Repo.find!(vm.id)
end

private def service : Hotdish::VMs::Service.class
  Hotdish::VMs::Service
end

private def params(**args) : Hotdish::VMs::Service::ReinstallParams
  Hotdish::VMs::Service::ReinstallParams.new(**args)
end

private def audit_count(action : String, result : String) : Int64
  Hotdish.db.reader.scalar("SELECT COUNT(*) FROM audit_log WHERE action = ? AND result = ?", action, result).as(Int64)
end

describe "Hotdish::VMs::Service.reinstall" do
  it "needs the typed name" do
    host = VMSpec.setup(ReinstallHost.new)
    VMSpec.seed_pool
    vm = make_vm(host)
    expect_raises(Hotdish::VMs::ValidationError, /type web01/) { service.reinstall(vm, params, "web02", VMSpec.actor) }
    host.calls.should be_empty
    Hotdish::VMs::Repo.find!(vm.id).status.should eq("ready")
    audit_count("vm.reinstall", "failed").should eq(1)
  end

  it "refuses while the VM is protected" do
    host = VMSpec.setup(ReinstallHost.new)
    VMSpec.seed_pool
    vm = make_vm(host, protect: true)
    expect_raises(Hotdish::VMs::ProtectedError, /protected/) { service.reinstall(vm, params, "web01", VMSpec.actor) }
    host.calls.should be_empty
    Hotdish::VMs::Repo.find!(vm.id).status.should eq("ready")
  end

  it "refuses a VM that is busy being created or deleted" do
    host = VMSpec.setup(ReinstallHost.new)
    VMSpec.seed_pool
    vm = make_vm(host)
    Hotdish::VMs::Repo.set_status(vm.id, "deleting")
    expect_raises(Hotdish::VMs::Error, /deleting/) { service.reinstall(vm, params, "web01", VMSpec.actor) }
    host.calls.should be_empty
  end

  it "lets a failed VM be tried again" do
    host = VMSpec.setup(ReinstallHost.new)
    VMSpec.seed_pool
    vm = make_vm(host)
    Hotdish::VMs::Repo.set_status(vm.id, "failed")
    service.reinstall(vm, params, "web01", VMSpec.actor).should be > 0
    Hotdish::VMs::Repo.find!(vm.id).status.should eq("provisioning")
  end

  it "keeps a failed VM failed when the reinstall stops before wiping it" do
    host = VMSpec.setup(ReinstallHost.new)
    VMSpec.seed_pool
    vm = make_vm(host)
    host.snapshots << "before"
    host.snapshot_delete_error = "disk is busy"
    Hotdish::VMs::Repo.set_status(vm.id, "failed")
    service.reinstall(vm, params, "web01", VMSpec.actor)
    VMSpec.wait_idle
    host.removed.should be_empty
    Hotdish::VMs::Repo.find!(vm.id).status.should eq("failed")
    Hotdish::VMs::Repo.set_status(vm.id, "provisioning")
    job_id = Hotdish.db.writer.exec("INSERT INTO jobs (host_id, vm_id, vm_name, kind, status, actor, params) VALUES (1, ?, 'web01', 'vm.reinstall', 'running', 'josh', ?)", vm.id, {"was" => "failed"}.to_json).last_insert_id
    Hotdish::VMs::Reconciler.reconcile_job(Hotdish::Jobs.find(job_id).not_nil!)
    Hotdish::VMs::Repo.find!(vm.id).status.should eq("failed")
  end

  it "refuses an image for another architecture" do
    host = VMSpec.setup(ReinstallHost.new)
    VMSpec.seed_pool
    vm = make_vm(host)
    arm = Hotdish::VMs::Images.find_by_name?("ubuntu-24.04-arm64").not_nil!
    expect_raises(Hotdish::VMs::ValidationError, /arm64/) { service.reinstall(vm, params(image_id: arm.id), "web01", VMSpec.actor) }
    Hotdish::VMs::Repo.find!(vm.id).status.should eq("ready")
  end

  it "keeps a vm on its vlan" do
    host = VMSpec.setup(ReinstallHost.new)
    Hotdish::VMs::IpPool.add_subnet(1_i64, "10.0.1.0/29", "10.0.1.1", ["1.1.1.1"], [] of String, VMSpec.actor, 120)
    vm = make_vm(host)
    service.reinstall(vm, params, "web01", VMSpec.actor)
    VMSpec.wait_idle
    host.provisioned.map(&.network.bridge).should eq(["hdbr120"])
    Hotdish::VMs::Repo.find!(vm.id).status.should eq("ready")
  end

  it "wipes nothing when the vlan can't be set up" do
    host = VMSpec.setup(ReinstallHost.new)
    Hotdish::VMs::IpPool.add_subnet(1_i64, "10.0.1.0/29", "10.0.1.1", ["1.1.1.1"], [] of String, VMSpec.actor, 120)
    vm = make_vm(host)
    host.snapshots << "before"
    host.vlan_error = "no room for another bridge"
    service.reinstall(vm, params, "web01", VMSpec.actor)
    VMSpec.wait_idle
    host.removed.should be_empty
    host.provisioned.should be_empty
    host.snapshots.should eq(["before"])
    Hotdish::VMs::Repo.find!(vm.id).status.should eq("ready")
  end

  it "wipes and provisions again with the same name, mac and address" do
    host = VMSpec.setup(ReinstallHost.new)
    VMSpec.seed_pool
    key = VMSpec.seed_key("laptop")
    VMSpec.seed_key("desktop", "AAAAdifferentblob")
    first = Hotdish::VMs::Scripts.create("10-rails", "echo rails", VMSpec.actor)
    second = Hotdish::VMs::Scripts.create("20-redis", "echo redis", VMSpec.actor)
    vm = make_vm(host, script_ids: [first.id, second.id])
    Hotdish.db.writer.exec("UPDATE vms SET notes = 'keep me' WHERE id = ?", vm.id)
    Hotdish.db.writer.exec("UPDATE backup_schedules SET frequency = 'weekly', hour = 4 WHERE vm_id = ?", vm.id)
    schedule = Hotdish.db.reader.query_one("SELECT frequency, hour FROM backup_schedules WHERE vm_id = ?", vm.id, as: {String, Int64})

    job_id = service.reinstall(vm, params(script_ids: [second.id], ssh_key_ids: [key.id]), "web01", VMSpec.actor)
    VMSpec.wait_idle

    host.calls.first(2).should eq(["remove_domain web01", "provision web01"])
    host.provisioned.size.should eq(1)
    spec = host.provisioned.first
    spec.name.should eq("web01")
    spec.network.mac.should eq(vm.mac)
    spec.network.address.should eq(vm.ip_address)
    spec.vcpus.should eq(vm.vcpus)
    spec.ram_mb.should eq(vm.ram_mb)
    spec.disk_gb.should eq(vm.disk_gb)
    spec.ssh_keys.should eq([key.public_key])
    spec.tailscale_auth_key.should eq("tskey-auth-spec")
    spec.startup_scripts.map(&.name).should eq(["Guest baseline", "20-redis"])

    fresh = Hotdish::VMs::Repo.find!(vm.id)
    fresh.status.should eq("ready")
    fresh.mac.should eq(vm.mac)
    fresh.ip_address.should eq(vm.ip_address)
    fresh.protected?.should be_false
    fresh.notes.should eq("keep me")
    fresh.uuid.should eq("uuid-web01")
    fresh.tailscale_ip.should eq("100.101.102.103")
    Hotdish::VMs::Scripts.for_vm(vm.id).map(&.name).should eq(["20-redis"])
    Hotdish.db.reader.query_one("SELECT frequency, hour FROM backup_schedules WHERE vm_id = ?", vm.id, as: {String, Int64}).should eq(schedule)
    Hotdish::VMs::IpPool.address_for(vm.id).not_nil!.state.should eq("used")

    job = Hotdish::Jobs.find(job_id).not_nil!
    job.kind.should eq("vm.reinstall")
    job.status.should eq("succeeded")
    job.log.should contain("reinstalled web01 from")
    audit_count("vm.reinstall", "ok").should eq(1)
    audit_count("vm.reinstalled", "ok").should eq(1)
  end

  it "keeps extra disks by default and attaches them again at the same targets" do
    host = VMSpec.setup(ReinstallHost.new)
    host.features << "reinstall_keeps_disks"
    VMSpec.seed_pool
    vm = make_vm(host)
    Hotdish.db.writer.exec("INSERT INTO vm_disks (vm_id, name, target, size_gb, formatted, pending_start) VALUES (?, 'data', 'vdc', 50, 1, 0), (?, 'logs', 'vdb', 10, 0, 1)", vm.id, vm.id)
    service.reinstall(vm, params, "web01", VMSpec.actor)
    VMSpec.wait_idle
    host.calls.first(2).should eq(["remove_domain_keeping_data_disks web01", "provision web01"])
    host.provisioned.first.data_disks.should eq([
      Hotdish::HostTypes::DataDisk.new("logs", 10_i64, "vdb", false),
      Hotdish::HostTypes::DataDisk.new("data", 50_i64, "vdc", true),
    ])
    disks = Hotdish::VMs::Disks.list(vm.id)
    disks.map { |disk| {disk.name, disk.target, disk.formatted, disk.pending_start} }.should eq([{"logs", "vdb", false, false}, {"data", "vdc", true, false}])
    Hotdish::VMs::Repo.find!(vm.id).status.should eq("ready")
    details = Hotdish.db.reader.query_one("SELECT details FROM audit_log WHERE action = 'vm.reinstall' AND result = 'ok'", as: String)
    JSON.parse(details)["extra_disks"].as_s.should eq("kept logs, data")
  end

  it "deletes the extra disks when asked to" do
    host = VMSpec.setup(ReinstallHost.new)
    host.features << "reinstall_keeps_disks"
    VMSpec.seed_pool
    vm = make_vm(host)
    Hotdish.db.writer.exec("INSERT INTO vm_disks (vm_id, name, target, size_gb, formatted) VALUES (?, 'data', 'vdb', 50, 1)", vm.id)
    service.reinstall(vm, params(delete_disks: true), "web01", VMSpec.actor)
    VMSpec.wait_idle
    host.calls.first(2).should eq(["remove_domain web01", "provision web01"])
    host.provisioned.first.data_disks.should be_empty
    Hotdish::VMs::Disks.list(vm.id).should be_empty
  end

  it "refuses to keep extra disks on a server whose agent can't, and says how to go on" do
    host = VMSpec.setup(ReinstallHost.new)
    VMSpec.seed_pool
    vm = make_vm(host)
    Hotdish.db.writer.exec("INSERT INTO vm_disks (vm_id, name, target, size_gb) VALUES (?, 'data', 'vdb', 50)", vm.id)
    expect_raises(Hotdish::VMs::ValidationError, /Also delete the extra disks/) { service.reinstall(vm, params, "web01", VMSpec.actor) }
    host.calls.should be_empty
    Hotdish::VMs::Repo.find!(vm.id).status.should eq("ready")
    service.reinstall(vm, params(delete_disks: true), "web01", VMSpec.actor)
    VMSpec.wait_idle
    host.calls.first(2).should eq(["remove_domain web01", "provision web01"])
  end

  it "keeps the current scripts, baseline and every key by default" do
    host = VMSpec.setup(ReinstallHost.new)
    VMSpec.seed_pool
    VMSpec.seed_key("laptop")
    VMSpec.seed_key("desktop", "AAAAdifferentblob")
    script = Hotdish::VMs::Scripts.create("rails", "echo rails", VMSpec.actor)
    vm = make_vm(host, script_ids: [script.id], baseline: false)
    service.reinstall(vm, params, "web01", VMSpec.actor)
    VMSpec.wait_idle
    spec = host.provisioned.first
    spec.startup_scripts.map(&.name).should eq(["rails"])
    spec.ssh_keys.size.should eq(2)
    Hotdish::VMs::Repo.find!(vm.id).baseline?.should be_false
  end

  it "can turn the baseline on and drop every script" do
    host = VMSpec.setup(ReinstallHost.new)
    VMSpec.seed_pool
    script = Hotdish::VMs::Scripts.create("rails", "echo rails", VMSpec.actor)
    vm = make_vm(host, script_ids: [script.id], baseline: false)
    service.reinstall(vm, params(script_ids: [] of Int64, baseline: true), "web01", VMSpec.actor)
    VMSpec.wait_idle
    host.provisioned.first.startup_scripts.map(&.name).should eq(["Guest baseline"])
    Hotdish::VMs::Scripts.for_vm(vm.id).should be_empty
    Hotdish::VMs::Repo.find!(vm.id).baseline?.should be_true
  end

  it "deletes snapshots before wiping" do
    host = VMSpec.setup(ReinstallHost.new)
    VMSpec.seed_pool
    vm = make_vm(host)
    host.snapshots = ["hd-20261201T000000Z", "hd-20261202T000000Z"]
    service.reinstall(vm, params, "web01", VMSpec.actor)
    VMSpec.wait_idle
    host.calls.first(3).should eq(["delete_all_snapshots web01", "remove_domain web01", "provision web01"])
    Hotdish::VMs::Repo.find!(vm.id).status.should eq("ready")
  end

  it "leaves the VM alone when its snapshots can't be deleted" do
    host = VMSpec.setup(ReinstallHost.new)
    VMSpec.seed_pool
    script = Hotdish::VMs::Scripts.create("rails", "echo rails", VMSpec.actor)
    vm = make_vm(host, script_ids: [script.id])
    host.snapshots = ["hd-20261201T000000Z"]
    host.snapshot_delete_error = "blockcommit failed"
    job_id = service.reinstall(vm, params(script_ids: [] of Int64), "web01", VMSpec.actor)
    VMSpec.wait_idle
    host.removed.should be_empty
    host.provisioned.should be_empty
    fresh = Hotdish::VMs::Repo.find!(vm.id)
    fresh.status.should eq("ready")
    fresh.uuid.should eq("uuid-web01")
    Hotdish::VMs::Scripts.for_vm(vm.id).map(&.name).should eq(["rails"])
    job = Hotdish::Jobs.find(job_id).not_nil!
    job.status.should eq("failed")
    job.log.should contain("nothing was wiped")
    audit_count("vm.reinstalled", "failed").should eq(1)
  end

  it "marks the VM failed when provisioning fails and keeps its address" do
    host = VMSpec.setup(ReinstallHost.new)
    VMSpec.seed_pool
    vm = make_vm(host)
    host.provision_error = "virt-install exploded"
    job_id = service.reinstall(vm, params, "web01", VMSpec.actor)
    VMSpec.wait_idle
    fresh = Hotdish::VMs::Repo.find!(vm.id)
    fresh.status.should eq("failed")
    fresh.ip_address.should eq(vm.ip_address)
    Hotdish::Jobs.find(job_id).not_nil!.status.should eq("failed")
    audit_count("vm.reinstalled", "failed").should eq(1)
    service.cleanup(fresh, "web01", VMSpec.actor)
    VMSpec.wait_idle
    Hotdish::VMs::Repo.find?(vm.id).should be_nil
  end

  it "swaps the old tailscale device for a fresh one" do
    host = VMSpec.setup(ReinstallHost.new)
    VMSpec.seed_pool
    client = SpecSupport::FakeTailscale.install
    client.devices << SpecSupport::FakeTailscale.device("dev-old", "web01", ["100.101.102.103"], true)
    vm = make_vm(host)
    vm.tailscale_device_id.should eq("dev-old")
    client.minted.clear
    client.devices.clear
    client.devices << SpecSupport::FakeTailscale.device("dev-new", "web01", ["100.101.102.103"], true)
    service.reinstall(vm, params, "web01", VMSpec.actor)
    VMSpec.wait_idle
    client.deleted.should eq(["dev-old"])
    client.minted.should eq(["hotdish web01"])
    Hotdish::VMs::Repo.find!(vm.id).tailscale_device_id.should eq("dev-new")
  end

  it "puts extra addresses and private networks back" do
    host = VMSpec.setup(ReinstallHost.new)
    VMSpec.seed_pool
    vm = make_vm(host)
    extra = Hotdish::VMs::IpPool.reserve(1_i64, vm.id, nil, false, vm.mac)
    Hotdish::VMs::IpPool.mark_used(extra.id)
    network = Hotdish::PrivateNetworks::Repo.insert(1_i64, "lan")
    Hotdish::PrivateNetworks::Repo.add_member(network.id, vm.id, "10.200.1.10", "52:54:00:12:34:56")
    host.interfaces["web01"] = [] of Hotdish::HostTypes::GuestInterface

    service.reinstall(vm, params, "web01", VMSpec.actor)
    VMSpec.wait_idle

    host.written[Hotdish::VMs::Netplan::PATH][0].should contain(extra.address)
    host.written[network.netplan_path][0].should contain("10.200.1.10")
    host.ensured.should eq([network.key])
    host.attached.should eq([{"web01", network.key, "52:54:00:12:34:56"}])
    host.execs.should contain(["netplan", "apply"])
    host.filters.last.should eq({"web01", vm.mac, [vm.ip_address.not_nil!, extra.address]})
    Hotdish::VMs::Repo.find!(vm.id).status.should eq("ready")
    Hotdish::VMs::IpPool.addresses_for(vm.id).map(&.address).should eq([vm.ip_address.not_nil!, extra.address])
  end

  it "refuses while an address change is pending" do
    host = VMSpec.setup(ReinstallHost.new)
    VMSpec.seed_pool
    vm = make_vm(host)
    Hotdish::VMs::IpPool.reserve(1_i64, vm.id, nil, false, vm.mac)
    expect_raises(Hotdish::VMs::Error, /reserved/) { service.reinstall(vm, params, "web01", VMSpec.actor) }
    host.calls.should be_empty
  end
end

describe Hotdish::VMs::Reconciler do
  it "puts an interrupted reinstall back to ready when the disk wasn't wiped yet" do
    host = VMSpec.setup(ReinstallHost.new)
    VMSpec.seed_pool
    vm = make_vm(host)
    Hotdish::VMs::Repo.set_status(vm.id, "provisioning")
    job_id = Hotdish.db.writer.exec("INSERT INTO jobs (host_id, vm_id, vm_name, kind, status, actor) VALUES (1, ?, 'web01', 'vm.reinstall', 'running', 'josh')", vm.id).last_insert_id
    Hotdish::VMs::Reconciler.run_on_boot
    Hotdish::VMs::Repo.find!(vm.id).status.should eq("ready")
    Hotdish::Jobs.find(job_id).not_nil!.status.should eq("failed")
  end

  it "fails an interrupted reinstall that already wiped the disk" do
    host = VMSpec.setup(ReinstallHost.new)
    VMSpec.seed_pool
    vm = make_vm(host)
    Hotdish.db.writer.exec("UPDATE vms SET status = 'provisioning', uuid = NULL WHERE id = ?", vm.id)
    Hotdish.db.writer.exec("INSERT INTO jobs (host_id, vm_id, vm_name, kind, status, actor) VALUES (1, ?, 'web01', 'vm.reinstall', 'running', 'josh')", vm.id)
    Hotdish::VMs::Reconciler.run_on_boot
    Hotdish::VMs::Repo.find!(vm.id).status.should eq("failed")
  end

  it "keeps the VM's own DNS servers" do
    host = ReinstallHost.new
    VMSpec.setup(host)
    VMSpec.seed_pool
    vm = make_vm(host)
    Hotdish.db.writer.exec("UPDATE vms SET dns = '9.9.9.9' WHERE id = ?", vm.id)
    service.reinstall(vm, params, "web01", VMSpec.actor)
    VMSpec.wait_idle
    host.provisioned.last.network.dns.should eq(["9.9.9.9"])
  end
end

describe "settings a reinstall keeps" do
  it "keeps the vm's own CPU, watchdog, memory and startup choices" do
    host = ReinstallHost.new
    VMSpec.setup(host)
    VMSpec.seed_pool
    vm = make_vm(host)
    setup = Hotdish::HostTypes::VmSetup.new(2, 2048_i64, "host-passthrough", watchdog: true, return_memory: false)
    host.config = Hotdish::HostTypes::VmConfig.new(setup, setup, false, true)
    Hotdish.db.writer.exec("UPDATE vms SET autostart = 0 WHERE id = ?", vm.id)
    service.reinstall(vm, params, "web01", VMSpec.actor)
    VMSpec.wait_idle
    spec = host.provisioned.last
    {spec.cpu_mode, spec.watchdog, spec.return_memory}.should eq({"host-passthrough", true, false})
    host.config_changes.map(&.autostart).should eq([false])
  end

  it "keeps the VM on its NUMA node and says when the host didn't keep it" do
    host = ReinstallHost.new
    VMSpec.setup(host)
    VMSpec.seed_pool
    vm = make_vm(host)
    nodes = [Hotdish::HostTypes::NumaNode.new(0, "0-3", 8192_i64), Hotdish::HostTypes::NumaNode.new(1, "4-7", 8192_i64)]
    placement = Hotdish::HostTypes::CpuPlacement.new(cpuset: "4-7", emulator_pin: "4-7", memory_mode: "strict", memory_nodes: "1")
    setup = Hotdish::HostTypes::VmSetup.new(2, 2048_i64, "host-model", placement: placement)
    host.config = Hotdish::HostTypes::VmConfig.new(setup, setup, true, true, nodes)
    job_id = service.reinstall(vm, params, "web01", VMSpec.actor)
    VMSpec.wait_idle
    host.provisioned.last.numa.should eq(Hotdish::HostTypes::NumaPin.new(1, true))
    log = Hotdish::Jobs.find(job_id).not_nil!.log
    log.should contain("keeping web01 on NUMA node 1")
    log.should_not contain("isn't pinned")
  end

  it "says when the host didn't keep the NUMA node" do
    host = NumaDroppingHost.new
    VMSpec.setup(host)
    VMSpec.seed_pool
    vm = make_vm(host)
    nodes = [Hotdish::HostTypes::NumaNode.new(0, "0-3", 8192_i64), Hotdish::HostTypes::NumaNode.new(1, "4-7", 8192_i64)]
    placement = Hotdish::HostTypes::CpuPlacement.new(cpuset: "4-7", emulator_pin: "4-7", memory_mode: "preferred", memory_nodes: "1")
    setup = Hotdish::HostTypes::VmSetup.new(2, 2048_i64, "host-model", placement: placement)
    host.config = Hotdish::HostTypes::VmConfig.new(setup, setup, true, true, nodes)
    unpinned = setup.copy_with(placement: Hotdish::HostTypes::CpuPlacement.new)
    host.after_provision = Hotdish::HostTypes::VmConfig.new(unpinned, unpinned, true, true, nodes)
    job_id = service.reinstall(vm, params, "web01", VMSpec.actor)
    VMSpec.wait_idle
    Hotdish::Jobs.find(job_id).not_nil!.log.should contain("isn't pinned to NUMA node 1 anymore")
    Hotdish::VMs::Repo.find!(vm.id).status.should eq("ready")
  end

  it "runs a hand-made pin on any CPU after a reinstall and says so" do
    host = ReinstallHost.new
    VMSpec.setup(host)
    VMSpec.seed_pool
    vm = make_vm(host)
    setup = Hotdish::HostTypes::VmSetup.new(2, 2048_i64, "host-model", placement: Hotdish::HostTypes::CpuPlacement.new(cpuset: "0-1"))
    host.config = Hotdish::HostTypes::VmConfig.new(setup, setup, true, true, [Hotdish::HostTypes::NumaNode.new(0, "0-3", 8192_i64)])
    job_id = service.reinstall(vm, params, "web01", VMSpec.actor)
    VMSpec.wait_idle
    host.provisioned.last.numa.should be_nil
    Hotdish::Jobs.find(job_id).not_nil!.log.should contain("set outside Hot Dish (Custom: vCPUs on CPUs 0-1 (node 0), memory from any node)")
  end

  it "falls back to the defaults when the settings can't be read" do
    host = ReinstallHost.new
    VMSpec.setup(host)
    VMSpec.seed_pool
    vm = make_vm(host)
    service.reinstall(vm, params, "web01", VMSpec.actor)
    VMSpec.wait_idle
    host.provisioned.last.cpu_mode.should eq("host-model")
    Hotdish::VMs::Repo.find!(vm.id).status.should eq("ready")
  end
end
