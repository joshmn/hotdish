require "./support/all"
require "../../src/hotdish/vms/service/config"
require "../../src/hotdish/vms/restarts"

class ConfigHost < VMSpec::StubHost
  property saved : Hotdish::HostTypes::VmSetup = Hotdish::HostTypes::VmSetup.new(vcpus: 2, ram_mb: 2048_i64, cpu_mode: "host-model", rng: true, discard: true, crash_recovery: true, disks: ["vda"])
  property running_setup : Hotdish::HostTypes::VmSetup? = nil
  property kvm : Bool = true
  property numa_nodes : Array(Hotdish::HostTypes::NumaNode)? = nil
  property config_reads = 0
  getter changes = [] of Hotdish::HostTypes::VmConfigChange

  def vm_config(name : String) : Hotdish::HostTypes::VmConfig
    @config_reads += 1
    info = domains[name]? || raise Hotdish::Host::NotFound.new("no domain #{name}")
    running = info.state.up? ? (@running_setup ||= @saved) : nil
    Hotdish::HostTypes::VmConfig.new(saved: @saved, running: running, autostart: info.autostart, kvm: @kvm, numa_nodes: @numa_nodes)
  end

  def change_vm_config(name : String, change : Hotdish::HostTypes::VmConfigChange) : Hotdish::HostTypes::VmConfig
    vm_config(name)
    @changes << change
    change.cpu_mode.try { |mode| @saved = @saved.copy_with(cpu_mode: mode) }
    change.watchdog.try { |on| @saved = @saved.copy_with(watchdog: on) }
    change.numa.try do |pin|
      node = pin.node.try { |id| (@numa_nodes || [] of Hotdish::HostTypes::NumaNode).find!(&.id.==(id)) }
      placement = node ? Hotdish::HostTypes::CpuPlacement.new(cpuset: node.cpus, emulator_pin: node.cpus, memory_mode: pin.strict ? "strict" : "preferred", memory_nodes: node.id.to_s) : Hotdish::HostTypes::CpuPlacement.new
      @saved = @saved.copy_with(placement: placement)
    end
    change.autostart.try do |on|
      info = domains[name]
      domains[name] = Hotdish::HostTypes::DomainInfo.new(name, info.uuid, info.state, info.vcpus, info.max_memory_kb, info.memory_kb, on, info.persistent, info.macs)
    end
    vm_config(name)
  end

  def provision(spec : Hotdish::HostTypes::ProvisionSpec, reporter : Hotdish::Jobs::Reporter) : String
    uuid = super
    @running_setup = @saved
    uuid
  end

  def set_resources(name : String, vcpus : Int32?, ram_mb : Int64?) : Nil
    super
    vcpus.try { |value| @saved = @saved.copy_with(vcpus: value) }
    ram_mb.try { |value| @saved = @saved.copy_with(ram_mb: value) }
  end

  def power(name : String, action : Hotdish::HostTypes::PowerAction) : Nil
    super
    state = domains[name].state
    @running_setup = state.up? ? (action.start? ? @saved : @running_setup) : nil
  end
end

private def config_vm(host : VMSpec::StubHost, name : String = "web01", protect : Bool = false) : Hotdish::VMs::VM
  VMSpec.seed_pool
  vm, _ = Hotdish::VMs::Service.create(VMSpec.params(name, protect: protect), VMSpec.actor)
  VMSpec.wait_idle
  host.calls.clear
  Hotdish::VMs::Repo.find!(vm.id)
end

describe "Hotdish::VMs::Pending.diff" do
  saved = Hotdish::HostTypes::VmSetup.new(vcpus: 4, ram_mb: 8192_i64, cpu_mode: "host-passthrough", watchdog: true, rng: true, discard: true, crash_recovery: true, disks: ["vda", "vdb"])
  running = Hotdish::HostTypes::VmSetup.new(vcpus: 2, ram_mb: 2048_i64, cpu_mode: "custom", cpu_model: "Skylake-Server", rng: false, discard: true, crash_recovery: true, disks: ["vda"])

  it "lists each setting that differs with what runs now and what comes after a restart" do
    config = Hotdish::HostTypes::VmConfig.new(saved: saved, running: running, autostart: true, kvm: true)
    rows = Hotdish::VMs::Pending.diff(config, {"vda" => "system disk", "vdb" => "data"})
    rows.map(&.key).should eq(["vcpus", "ram_mb", "cpu_mode", "watchdog", "rng", "disks"])
    rows.find!(&.key.==("vcpus")).before.should eq("2")
    rows.find!(&.key.==("vcpus")).after.should eq("4")
    rows.find!(&.key.==("ram_mb")).before.should eq("2 GB")
    rows.find!(&.key.==("ram_mb")).after.should eq("8 GB")
    rows.find!(&.key.==("cpu_mode")).before.should eq("Like the host's CPU (host-model, Skylake-Server)")
    rows.find!(&.key.==("cpu_mode")).after.should eq("Exactly the host's CPU (host-passthrough)")
    rows.find!(&.key.==("watchdog")).after.should eq("On")
    rows.find!(&.key.==("disks")).before.should eq("system disk")
    rows.find!(&.key.==("disks")).after.should eq("system disk, data")
  end

  it "treats a running host-model CPU, which libvirt expands to a named model, as unchanged" do
    model = saved.copy_with(cpu_mode: "host-model")
    config = Hotdish::HostTypes::VmConfig.new(saved: model, running: model.copy_with(cpu_mode: "custom", cpu_model: "EPYC"), autostart: true, kvm: true)
    Hotdish::VMs::Pending.diff(config).should be_empty
  end

  it "has nothing pending for a VM that isn't running" do
    config = Hotdish::HostTypes::VmConfig.new(saved: saved, running: nil, autostart: true, kvm: true)
    Hotdish::VMs::Pending.diff(config).should be_empty
  end

  it "doesn't flag a feature the saved setup lacks but the running VM has" do
    config = Hotdish::HostTypes::VmConfig.new(saved: running.copy_with(rng: false), running: running.copy_with(rng: true), autostart: true, kvm: true)
    Hotdish::VMs::Pending.diff(config).map(&.key).should_not contain("rng")
  end
end

describe "changing a VM's CPU model, watchdog and autostart" do
  it "saves the CPU model, lists it as waiting for a restart and clears it after the restart job" do
    host = ConfigHost.new
    VMSpec.setup(host)
    vm = config_vm(host)
    result = Hotdish::VMs::Service.change_config(vm, "host-passthrough", nil, nil, VMSpec.actor)
    result.config.saved.cpu_mode.should eq("host-passthrough")
    result.pending.changes.map(&.key).should eq(["cpu_mode"])
    Hotdish::VMs::Pending.waiting_ids.should contain(vm.id)
    host.calls.none?(&.starts_with?("power")).should be_true
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM audit_log WHERE action = 'vm.config' AND result = 'ok'", as: Int64).should eq(1)

    job_id = Hotdish::VMs::Service.restart(vm, VMSpec.actor)
    VMSpec.wait_idle
    Hotdish::Jobs.find(job_id).not_nil!.status.should eq("succeeded")
    host.calls.should contain("power web01 shutdown")
    host.calls.should contain("power web01 start")
    Hotdish::VMs::Pending.cached(vm.id).not_nil!.changes.should be_empty
    Hotdish::VMs::Pending.waiting_ids.should_not contain(vm.id)
  end

  it "refuses an unknown CPU model, a no-op and a CPU change on a server without KVM" do
    host = ConfigHost.new
    VMSpec.setup(host)
    vm = config_vm(host)
    expect_raises(Hotdish::VMs::ValidationError, /host-model or host-passthrough/) do
      Hotdish::VMs::Service.change_config(vm, "host-modle", nil, nil, VMSpec.actor)
    end
    expect_raises(Hotdish::VMs::ValidationError, /nothing to change/) do
      Hotdish::VMs::Service.change_config(vm, "host-model", nil, true, VMSpec.actor)
    end
    host.kvm = false
    expect_raises(Hotdish::VMs::ValidationError, /has no KVM/) do
      Hotdish::VMs::Service.change_config(vm, "host-passthrough", nil, nil, VMSpec.actor)
    end
    host.changes.should be_empty
  end

  it "sets the watchdog up inside the VM before adding the device" do
    host = ConfigHost.new
    VMSpec.setup(host)
    vm = config_vm(host)
    result = Hotdish::VMs::Service.change_config(vm, nil, true, nil, VMSpec.actor)
    host.written[Hotdish::VMs::Service::WATCHDOG_CONFIG][0].should eq(Hotdish::GuestWatchdog::CONFIG)
    host.written[Hotdish::VMs::Service::WATCHDOG_SCRIPT].should eq({Hotdish::GuestWatchdog::SCRIPT, 0o755})
    host.written.has_key?(Hotdish::VMs::Service::WATCHDOG_UNIT).should be_true
    host.execs.should contain(["/bin/sh", "-c", Hotdish::VMs::Service::WATCHDOG_ENABLE])
    host.changes.last.watchdog.should eq(true)
    result.pending.changes.map(&.key).should eq(["watchdog"])
  end

  it "won't turn the watchdog on when the guest agent doesn't answer, and changes nothing" do
    host = ConfigHost.new
    VMSpec.setup(host)
    vm = config_vm(host)
    host.agent_alive = false
    expect_raises(Hotdish::VMs::Error, /guest agent answering/) do
      Hotdish::VMs::Service.change_config(vm, nil, true, nil, VMSpec.actor)
    end
    host.changes.should be_empty
    host.written.should be_empty
  end

  it "takes the watchdog out of the guest when it's turned off, and says so when the agent is gone" do
    host = ConfigHost.new
    host.saved = host.saved.copy_with(watchdog: true)
    VMSpec.setup(host)
    vm = config_vm(host)
    Hotdish::VMs::Service.change_config(vm, nil, false, nil, VMSpec.actor).notes.should be_empty
    host.execs.should contain(["/bin/sh", "-c", Hotdish::VMs::Service::WATCHDOG_DISABLE])
    host.saved = host.saved.copy_with(watchdog: true)
    host.agent_alive = false
    notes = Hotdish::VMs::Service.change_config(vm, nil, false, nil, VMSpec.actor).notes
    notes.first.should contain("were left alone")
    host.saved.watchdog.should be_false
  end

  it "refuses the watchdog on a VM installed from an ISO" do
    host = ConfigHost.new
    VMSpec.setup(host)
    vm = config_vm(host)
    Hotdish.db.writer.exec("UPDATE vms SET image_id = (SELECT id FROM images WHERE name = ?) WHERE id = ?", Hotdish::VMs::GuestOs::ISO_IMAGES.first, vm.id)
    iso_vm = Hotdish::VMs::Repo.find!(vm.id)
    Hotdish::VMs::GuestOs.iso?(iso_vm).should be_true
    expect_raises(Hotdish::VMs::ValidationError, /cloud image/) do
      Hotdish::VMs::Service.change_config(iso_vm, nil, true, nil, VMSpec.actor)
    end
    host.changes.should be_empty
  end

  it "turns start with the server off right away and keeps it through a move or restore" do
    host = ConfigHost.new
    VMSpec.setup(host)
    vm = config_vm(host)
    result = Hotdish::VMs::Service.change_config(vm, nil, nil, false, VMSpec.actor)
    result.config.autostart.should be_false
    result.pending.changes.should be_empty
    Hotdish.db.reader.query_one("SELECT autostart FROM vms WHERE id = ?", vm.id, as: Int64).should eq(0)
    host.changes.clear
    reporter = Hotdish::Jobs::MemoryReporter.new
    Hotdish::VMs::Service.reapply_autostart(host, vm.id, reporter)
    host.changes.map(&.autostart).should eq([false])
    Hotdish.db.writer.exec("UPDATE vms SET autostart = 1 WHERE id = ?", vm.id)
    Hotdish::VMs::Service.reapply_autostart(host, vm.id, reporter)
    host.changes.size.should eq(1)
  end

  it "says plainly when the agent is too old" do
    host = VMSpec.setup
    vm = config_vm(host)
    expect_raises(Hotdish::VMs::Error, /update local first, its agent is too old/) do
      Hotdish::VMs::Service.change_config(vm, "host-passthrough", nil, nil, VMSpec.actor)
    end
    Hotdish::VMs::Pending.refresh(vm).should be_nil
  end
end

describe "pending changes from a resize" do
  it "lists vCPUs and RAM as waiting and keeps the cached list fresh" do
    host = ConfigHost.new
    VMSpec.setup(host)
    vm = config_vm(host)
    Hotdish::VMs::Service.resize(vm, 4, 4096_i64, nil, false, VMSpec.actor).should be_nil
    state = Hotdish::VMs::Pending.cached(vm.id).not_nil!
    state.changes.map(&.key).should eq(["vcpus", "ram_mb"])
    reads = host.config_reads
    Hotdish::VMs::Pending.current(Hotdish::VMs::Repo.find!(vm.id)).not_nil!.changes.size.should eq(2)
    host.config_reads.should eq(reads)
    Hotdish::VMs::Pending.current(Hotdish::VMs::Repo.find!(vm.id), Time.utc + 10.minutes)
    host.config_reads.should eq(reads + 1)
  end

  it "clears the list when the VM is started again from Hot Dish" do
    host = ConfigHost.new
    VMSpec.setup(host)
    vm = config_vm(host)
    Hotdish::VMs::Service.resize(vm, 4, nil, nil, false, VMSpec.actor)
    Hotdish::VMs::Service.force_off(Hotdish::VMs::Repo.find!(vm.id), VMSpec.actor)
    Hotdish::VMs::Pending.cached(vm.id).not_nil!.changes.should be_empty
    Hotdish::VMs::Service.start(Hotdish::VMs::Repo.find!(vm.id), VMSpec.actor)
    Hotdish::VMs::Pending.cached(vm.id).not_nil!.changes.should be_empty
  end
end

describe Hotdish::VMs::Restarts do
  it "schedules one restart per VM, refuses the past and far future, and cancels" do
    host = ConfigHost.new
    VMSpec.setup(host)
    vm = config_vm(host)
    now = Time.utc
    expect_raises(Hotdish::VMs::ValidationError, /future/) { Hotdish::VMs::Restarts.schedule(vm, now - 1.minute, VMSpec.actor, now) }
    expect_raises(Hotdish::VMs::ValidationError, /90 days/) { Hotdish::VMs::Restarts.schedule(vm, now + 91.days, VMSpec.actor, now) }
    Hotdish::VMs::Restarts.schedule(vm, now + 1.hour, VMSpec.actor, now)
    Hotdish::VMs::Restarts.schedule(vm, now + 2.hours, VMSpec.actor, now)
    Hotdish::VMs::Restarts.all.size.should eq(1)
    Hotdish::VMs::Restarts.find?(vm.id).not_nil!.run_at.should eq((now + 2.hours).to_unix)
    Hotdish::VMs::Restarts.cancel(vm, VMSpec.actor)
    Hotdish::VMs::Restarts.find?(vm.id).should be_nil
    expect_raises(Hotdish::VMs::NotFoundError) { Hotdish::VMs::Restarts.cancel(vm, VMSpec.actor) }
  end

  it "restarts a VM when its time comes and something waits" do
    host = ConfigHost.new
    VMSpec.setup(host)
    vm = config_vm(host)
    Hotdish::VMs::Service.change_config(vm, "host-passthrough", nil, nil, VMSpec.actor)
    now = Time.utc
    Hotdish::VMs::Restarts.schedule(vm, now + 1.hour, VMSpec.actor, now)
    Hotdish::VMs::Restarts.tick(now + 30.minutes)
    host.calls.none?(&.starts_with?("power")).should be_true
    Hotdish::VMs::Restarts.tick(now + 61.minutes)
    VMSpec.wait_idle
    host.calls.should contain("power web01 start")
    Hotdish::VMs::Restarts.find?(vm.id).should be_nil
    Hotdish::VMs::Pending.cached(vm.id).not_nil!.changes.should be_empty
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM audit_log WHERE action = 'vm.restart' AND actor = 'schedule' AND result = 'ok'", as: Int64).should eq(1)
  end

  it "skips the restart when nothing waits by then" do
    host = ConfigHost.new
    VMSpec.setup(host)
    vm = config_vm(host)
    now = Time.utc
    Hotdish::VMs::Restarts.schedule(vm, now + 1.minute, VMSpec.actor, now)
    Hotdish::VMs::Restarts.tick(now + 2.minutes)
    VMSpec.wait_idle
    host.calls.none?(&.starts_with?("power")).should be_true
    Hotdish::VMs::Restarts.find?(vm.id).should be_nil
    Hotdish.db.reader.query_one("SELECT details FROM audit_log WHERE action = 'vm.restart' ORDER BY id DESC LIMIT 1", as: String).should contain("nothing was waiting")
  end

  it "tries again next minute when the server doesn't answer" do
    host = ConfigHost.new
    VMSpec.setup(host)
    vm = config_vm(host)
    Hotdish::VMs::Service.change_config(vm, "host-passthrough", nil, nil, VMSpec.actor)
    now = Time.utc
    Hotdish::VMs::Restarts.schedule(vm, now + 1.minute, VMSpec.actor, now)
    host.is_online = false
    Hotdish::VMs::Restarts.tick(now + 2.minutes)
    scheduled = Hotdish::VMs::Restarts.find?(vm.id).not_nil!
    scheduled.last_error.not_nil!.should contain("didn't answer")
    host.is_online = true
    Hotdish::VMs::Restarts.tick(now + 3.minutes)
    VMSpec.wait_idle
    Hotdish::VMs::Restarts.find?(vm.id).should be_nil
    host.calls.should contain("power web01 start")
  end

  it "rechecks VMs with waiting changes so a restart made outside Hot Dish clears them" do
    host = ConfigHost.new
    VMSpec.setup(host)
    vm = config_vm(host)
    Hotdish::VMs::Service.change_config(vm, "host-passthrough", nil, nil, VMSpec.actor)
    host.running_setup = host.saved
    Hotdish::VMs::Restarts.reset!
    Hotdish::VMs::Restarts.sweep(Time.utc)
    Hotdish::VMs::Pending.waiting_ids.should be_empty
  end
end

describe "per-VM DNS servers" do
  it "parses, normalizes and caps the list" do
    Hotdish::VMs::VmDns.parse(["1.1.1.1, 2606:4700:4700::1111", "1.1.1.1"]).should eq(["1.1.1.1", "2606:4700:4700::1111"])
    expect_raises(Hotdish::VMs::ValidationError, /doesn't look like/) { Hotdish::VMs::VmDns.parse(["dns.google"]) }
    expect_raises(Hotdish::VMs::ValidationError, /up to 6 DNS servers/) { Hotdish::VMs::VmDns.parse((1..7).map { |n| "10.0.0.#{n}" }) }
  end

  it "writes the VM's own servers inside it and keeps using them for later network changes" do
    host = ConfigHost.new
    host.exec_timeout_on_netplan = false
    VMSpec.setup(host)
    vm = config_vm(host)
    job_id = Hotdish::VMs::Service.set_dns(vm, ["9.9.9.9"], VMSpec.actor)
    VMSpec.wait_idle
    Hotdish::Jobs.find(job_id).not_nil!.status.should eq("succeeded")
    Hotdish::VMs::VmDns.for(vm.id).should eq(["9.9.9.9"])
    host.written[Hotdish::VMs::Netplan::PATH][0].should contain("9.9.9.9")
    host.written[Hotdish::VMs::Netplan::PATH][0].should_not contain("1.1.1.1")
    host.execs.should contain(["netplan", "apply"])
    addresses = Hotdish::VMs::IpPool.addresses_for(vm.id)
    Hotdish::VMs::Networking.network_spec_for(vm.id, vm.mac, "br0").not_nil!.dns.should eq(["9.9.9.9"])
    Hotdish::VMs::VmDns.effective(addresses, Hotdish::VMs::VmDns.for(vm.id)).should eq(["9.9.9.9"])
    actions = Hotdish.db.reader.query_all("SELECT action FROM audit_log WHERE action LIKE 'vm.dns%' ORDER BY id", as: String)
    actions.should eq(["vm.dns_requested", "vm.dns"])
  end

  it "goes back to the address range's servers with an empty list" do
    host = ConfigHost.new
    host.exec_timeout_on_netplan = false
    VMSpec.setup(host)
    vm = config_vm(host)
    Hotdish.db.writer.exec("UPDATE vms SET dns = '9.9.9.9' WHERE id = ?", vm.id)
    Hotdish::VMs::Service.set_dns(vm, [] of String, VMSpec.actor)
    VMSpec.wait_idle
    Hotdish::VMs::VmDns.for(vm.id).should be_nil
    expect_raises(Hotdish::VMs::ValidationError, /nothing to change/) do
      Hotdish::VMs::Service.set_dns(vm, [] of String, VMSpec.actor)
    end
  end

  it "needs the VM running" do
    host = ConfigHost.new
    VMSpec.setup(host)
    vm = config_vm(host)
    Hotdish::VMs::Service.force_off(vm, VMSpec.actor)
    expect_raises(Hotdish::VMs::Error, /isn't running/) do
      Hotdish::VMs::Service.set_dns(Hotdish::VMs::Repo.find!(vm.id), ["9.9.9.9"], VMSpec.actor)
    end
  end
end

private def numa_nodes : Array(Hotdish::HostTypes::NumaNode)
  [
    Hotdish::HostTypes::NumaNode.new(0, "0-3,8-11", 4096_i64),
    Hotdish::HostTypes::NumaNode.new(1, "4-7,12-15", 4096_i64),
  ]
end

describe "Hotdish::VMs::Pending CPU placement" do
  base = Hotdish::HostTypes::VmSetup.new(vcpus: 2, ram_mb: 2048_i64, cpu_mode: "host-model")
  node0 = Hotdish::HostTypes::CpuPlacement.new(cpuset: "0-3,8-11", emulator_pin: "0-3,8-11", memory_mode: "preferred", memory_nodes: "0")

  it "names any CPU, a node and a hand-made pin" do
    Hotdish::VMs::Pending.placement_label(base, numa_nodes).should eq("Any CPU on the host")
    Hotdish::VMs::Pending.placement_label(base.copy_with(placement: node0), numa_nodes).should eq("Node 0, CPUs 0-3,8-11, memory from node 0 first")
    strict = base.copy_with(placement: node0.copy_with(memory_mode: "strict"))
    Hotdish::VMs::Pending.placement_label(strict, numa_nodes).should eq("Node 0, CPUs 0-3,8-11, memory only from node 0")
    cores = base.copy_with(placement: Hotdish::HostTypes::CpuPlacement.new(cpuset: "0-1"))
    Hotdish::VMs::Pending.placement_label(cores, numa_nodes).should eq("Custom: vCPUs on CPUs 0-1 (node 0), memory from any node")
    pins = [Hotdish::HostTypes::VcpuPin.new(0, "0"), Hotdish::HostTypes::VcpuPin.new(1, "1")]
    by_hand = base.copy_with(placement: Hotdish::HostTypes::CpuPlacement.new(vcpu_pins: pins, emulator_pin: "2", memory_mode: "interleave", memory_nodes: "0-1"))
    Hotdish::VMs::Pending.placement_label(by_hand, numa_nodes).should eq("Custom: vCPUs pinned one by one, QEMU on CPUs 2, memory spread over nodes 0-1")
    numad = base.copy_with(placement: Hotdish::HostTypes::CpuPlacement.new(automatic: true))
    Hotdish::VMs::Pending.placement_label(numad, numa_nodes).should eq("Custom: placed by numad")
  end

  it "waits for a restart when the saved pin differs from the running one, however it's written" do
    pinned = base.copy_with(placement: node0)
    config = Hotdish::HostTypes::VmConfig.new(saved: pinned, running: base, autostart: true, kvm: true, numa_nodes: numa_nodes)
    row = Hotdish::VMs::Pending.diff(config).find!(&.key.==("placement"))
    row.before.should eq("Any CPU on the host")
    row.after.should eq("Node 0, CPUs 0-3,8-11, memory from node 0 first")
    same = base.copy_with(placement: node0.copy_with(cpuset: "8,9,10,11,0,1,2,3"))
    Hotdish::VMs::Pending.diff(config.copy_with(running: same)).should be_empty
  end
end

describe "pinning a VM to a NUMA node" do
  it "saves the node, waits for a restart and audits it" do
    host = ConfigHost.new
    host.numa_nodes = numa_nodes
    VMSpec.setup(host)
    vm = config_vm(host)
    result = Hotdish::VMs::Service.change_config(vm, nil, nil, nil, VMSpec.actor, numa_node: "1", numa_strict: false)
    host.changes.last.numa.should eq(Hotdish::HostTypes::NumaPin.new(1, false))
    result.config.saved.numa_node(numa_nodes).try(&.id).should eq(1)
    result.pending.changes.map(&.key).should eq(["placement"])
    details = Hotdish.db.reader.query_one("SELECT details FROM audit_log WHERE action = 'vm.config' AND result = 'ok'", as: String)
    details.should contain("numa_node")
  end

  it "treats the same node again as nothing to change, and changes only the memory rule when asked" do
    host = ConfigHost.new
    host.numa_nodes = numa_nodes
    VMSpec.setup(host)
    vm = config_vm(host)
    Hotdish::VMs::Service.change_config(vm, nil, nil, nil, VMSpec.actor, numa_node: "0")
    expect_raises(Hotdish::VMs::ValidationError, /nothing to change/) do
      Hotdish::VMs::Service.change_config(vm, nil, nil, nil, VMSpec.actor, numa_node: "0", numa_strict: false)
    end
    Hotdish::VMs::Service.change_config(vm, nil, nil, nil, VMSpec.actor, numa_strict: true)
    host.changes.last.numa.should eq(Hotdish::HostTypes::NumaPin.new(0, true))
    Hotdish::VMs::Service.change_config(vm, nil, nil, nil, VMSpec.actor, numa_node: "any", numa_strict: true)
    host.changes.last.numa.should eq(Hotdish::HostTypes::NumaPin.new)
    expect_raises(Hotdish::VMs::ValidationError, /nothing to change/) do
      Hotdish::VMs::Service.change_config(vm, nil, nil, nil, VMSpec.actor, numa_node: "any", numa_strict: false)
    end
  end

  it "leaves a hand-made pin alone unless something else is picked" do
    host = ConfigHost.new
    host.numa_nodes = numa_nodes
    host.saved = host.saved.copy_with(placement: Hotdish::HostTypes::CpuPlacement.new(cpuset: "0-1"))
    VMSpec.setup(host)
    vm = config_vm(host)
    expect_raises(Hotdish::VMs::ValidationError, /nothing to change/) do
      Hotdish::VMs::Service.change_config(vm, nil, nil, nil, VMSpec.actor, numa_node: nil, numa_strict: true)
    end
    Hotdish::VMs::Service.change_config(vm, nil, nil, nil, VMSpec.actor, numa_node: "any")
    host.saved.placement.pinned?.should be_false
  end

  it "refuses a pin that can't work" do
    host = ConfigHost.new
    host.numa_nodes = numa_nodes
    VMSpec.setup(host)
    vm = config_vm(host)
    expect_raises(Hotdish::VMs::ValidationError, /no NUMA node 4. Its nodes are 0, 1/) do
      Hotdish::VMs::Service.change_config(vm, nil, nil, nil, VMSpec.actor, numa_node: "4")
    end
    expect_raises(Hotdish::VMs::ValidationError, /any or a node number/) do
      Hotdish::VMs::Service.change_config(vm, nil, nil, nil, VMSpec.actor, numa_node: "socket0")
    end
    host.saved = host.saved.copy_with(vcpus: 9)
    expect_raises(Hotdish::VMs::ValidationError, /9 vCPUs and node 0 has 8 CPUs/) do
      Hotdish::VMs::Service.change_config(vm, nil, nil, nil, VMSpec.actor, numa_node: "0")
    end
    host.saved = host.saved.copy_with(vcpus: 2, ram_mb: 8192_i64)
    expect_raises(Hotdish::VMs::ValidationError, /8 GB of memory and node 0 has 4 GB/) do
      Hotdish::VMs::Service.change_config(vm, nil, nil, nil, VMSpec.actor, numa_node: "0", numa_strict: true)
    end
    Hotdish::VMs::Service.change_config(vm, nil, nil, nil, VMSpec.actor, numa_node: "0", numa_strict: false)
    host.numa_nodes = [numa_nodes.first]
    expect_raises(Hotdish::VMs::ValidationError, /one NUMA node/) do
      Hotdish::VMs::Service.change_config(vm, nil, nil, nil, VMSpec.actor, numa_node: "1")
    end
    host.numa_nodes = nil
    host.saved = host.saved.copy_with(placement: Hotdish::HostTypes::CpuPlacement.new)
    expect_raises(Hotdish::VMs::ValidationError, /too old to pin/) do
      Hotdish::VMs::Service.change_config(vm, nil, nil, nil, VMSpec.actor, numa_node: "0")
    end
  end
end
