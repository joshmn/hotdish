require "./support/all"

private def provisioning_vm(name : String = "web01") : {Int64, Int64}
  vm_id = Hotdish.db.writer.exec(
    "INSERT INTO vms (host_id, name, mac, image_id, vcpus, ram_mb, disk_gb, status) VALUES (1, ?, ?, 1, 2, 2048, 20, 'provisioning')",
    name, "52:54:00:aa:bb:#{name[-2..]}"
  ).last_insert_id
  Hotdish::VMs::IpPool.reserve(1_i64, vm_id)
  job_id = Hotdish.db.writer.exec(
    "INSERT INTO jobs (host_id, vm_id, vm_name, kind, status, actor) VALUES (1, ?, ?, 'vm.create', 'running', 'josh')", vm_id, name
  ).last_insert_id
  {vm_id, job_id}
end

private def ready_vm_with_pending_change(host : VMSpec::StubHost) : {Int64, Hotdish::VMs::IpPool::Address, Hotdish::VMs::IpPool::Address, Int64}
  vm_id, create_job = provisioning_vm
  Hotdish.db.writer.exec("UPDATE vms SET status = 'ready' WHERE id = ?", vm_id)
  Hotdish.db.writer.exec("UPDATE jobs SET status = 'succeeded' WHERE id = ?", create_job)
  old = Hotdish::VMs::IpPool.address_for(vm_id).not_nil!
  Hotdish::VMs::IpPool.mark_used(old.id)
  fresh = Hotdish::VMs::IpPool.reserve(1_i64, vm_id)
  job_id = Hotdish.db.writer.exec("INSERT INTO jobs (host_id, vm_id, vm_name, kind, status, actor) VALUES (1, ?, 'web01', 'vm.change_ip', 'running', 'josh')", vm_id).last_insert_id
  host.add_domain("web01")
  {vm_id, old, fresh, job_id}
end

private def interrupted_removal(host : VMSpec::StubHost) : {String, String}
  vm, _ = Hotdish::VMs::Service.create(VMSpec.params("web01"), VMSpec.actor)
  VMSpec.wait_idle
  main = Hotdish::VMs::IpPool.address_for(vm.id).not_nil!
  extra = Hotdish::VMs::IpPool.reserve(1_i64, vm.id, "10.0.0.9", false, vm.mac, Hotdish::VMs::IpPool.vlan_match_for(vm.id))
  Hotdish::VMs::IpPool.mark_used(extra.id)
  host.filters.clear
  Hotdish.db.writer.exec("INSERT INTO jobs (host_id, vm_id, vm_name, kind, status, actor, params) VALUES (1, ?, 'web01', 'vm.remove_ip', 'running', 'josh', ?)", vm.id, {address: extra.address}.to_json)
  {main.address, extra.address}
end

describe Hotdish::VMs::Reconciler do
  it "never auto finishes a create, even when the domain is up and the agent answers" do
    host = VMSpec.setup
    VMSpec.seed_pool
    vm_id, job_id = provisioning_vm
    host.add_domain("web01")
    Hotdish::VMs::Reconciler.run_on_boot
    Hotdish::VMs::Repo.find!(vm_id).status.should eq("failed")
    job = Hotdish::Jobs.find(job_id).not_nil!
    job.status.should eq("failed")
    job.error.should eq("interrupted by restart")
    job.log.should contain("post-boot steps")
    Hotdish::VMs::IpPool.address_for(vm_id).not_nil!.state.should eq("reserved")
  end

  it "fails the job and the VM when the domain is gone, stopped or the agent is dead" do
    host = VMSpec.setup
    VMSpec.seed_pool
    first_vm, first_job = provisioning_vm("web01")
    second_vm, second_job = provisioning_vm("web02")
    host.add_domain("web02", Hotdish::HostTypes::DomainState::ShutOff)
    Hotdish::VMs::Reconciler.run_on_boot
    {first_vm, second_vm}.each { |id| Hotdish::VMs::Repo.find!(id).status.should eq("failed") }
    {first_job, second_job}.each { |id| Hotdish::Jobs.find(id).not_nil!.status.should eq("failed") }
  end

  it "leaves jobs alone while their host isn't registered and handles them in reconcile_host" do
    VMSpec.setup
    Hotdish::Hosts.clear
    VMSpec.seed_pool
    vm_id, job_id = provisioning_vm
    Hotdish::VMs::Reconciler.run_on_boot
    Hotdish::VMs::Repo.find!(vm_id).status.should eq("provisioning")
    Hotdish::Jobs.find(job_id).not_nil!.status.should eq("running")
    Hotdish::VMs::Reconciler.reconcile_host(1_i64)
    Hotdish::VMs::Repo.find!(vm_id).status.should eq("provisioning")
    Hotdish::Hosts.register(VMSpec::StubHost.new)
    Hotdish::VMs::Reconciler.reconcile_host(2_i64)
    Hotdish::Jobs.find(job_id).not_nil!.status.should eq("running")
    Hotdish::VMs::Reconciler.reconcile_host(1_i64)
    Hotdish::VMs::Repo.find!(vm_id).status.should eq("failed")
    Hotdish::Jobs.find(job_id).not_nil!.error.should eq("interrupted by restart")
  end

  it "ignores jobs created after boot" do
    VMSpec.setup
    VMSpec.seed_pool
    vm_id, job_id = provisioning_vm
    Hotdish::VMs::Reconciler.boot_at = 0_i64
    Hotdish::VMs::Reconciler.run_on_boot
    Hotdish::Jobs.find(job_id).not_nil!.status.should eq("running")
  end

  it "fails interrupted jobs of other kinds without touching a ready VM" do
    VMSpec.setup
    VMSpec.seed_pool
    vm_id, create_job = provisioning_vm
    Hotdish.db.writer.exec("UPDATE vms SET status = 'ready' WHERE id = ?", vm_id)
    Hotdish.db.writer.exec("UPDATE jobs SET status = 'succeeded' WHERE id = ?", create_job)
    other = Hotdish.db.writer.exec("INSERT INTO jobs (host_id, vm_id, vm_name, kind, status, actor) VALUES (1, ?, 'web01', 'backup.run', 'queued', 'system')", vm_id).last_insert_id
    Hotdish::VMs::Reconciler.run_on_boot
    Hotdish::Jobs.find(other).not_nil!.status.should eq("failed")
    Hotdish::VMs::Repo.find!(vm_id).status.should eq("ready")
  end

  it "finishes an interrupted ip change when the guest already shows the new address" do
    host = VMSpec.setup
    VMSpec.seed_pool
    vm_id, old, fresh, job_id = ready_vm_with_pending_change(host)
    host.interfaces["web01"] = [Hotdish::HostTypes::GuestInterface.new("eth0", nil, ["#{fresh.address}/28"])]
    Hotdish::VMs::Reconciler.run_on_boot
    Hotdish::VMs::IpPool.address_for(vm_id).not_nil!.address.should eq(fresh.address)
    Hotdish::VMs::IpPool.address_for(vm_id).not_nil!.state.should eq("used")
    Hotdish::VMs::IpPool.find_address?(1_i64, old.address).not_nil!.state.should eq("free")
    host.filters.map(&.[2]).should eq([[fresh.address]])
    Hotdish::Jobs.find(job_id).not_nil!.status.should eq("failed")
  end

  it "releases the reserved address when the guest still shows the old one" do
    host = VMSpec.setup
    VMSpec.seed_pool
    vm_id, old, fresh, _ = ready_vm_with_pending_change(host)
    host.interfaces["web01"] = [Hotdish::HostTypes::GuestInterface.new("eth0", nil, [old.address])]
    Hotdish::VMs::Reconciler.run_on_boot
    Hotdish::VMs::IpPool.find_address?(1_i64, fresh.address).not_nil!.state.should eq("free")
    Hotdish::VMs::IpPool.address_for(vm_id).not_nil!.address.should eq(old.address)
    host.filters.should be_empty
  end

  it "holds both addresses and logs it when the agent is dead" do
    host = VMSpec.setup
    VMSpec.seed_pool
    vm_id, old, fresh, job_id = ready_vm_with_pending_change(host)
    host.agent_alive = false
    Hotdish::VMs::Reconciler.run_on_boot
    Hotdish::VMs::IpPool.find_address?(1_i64, fresh.address).not_nil!.state.should eq("reserved")
    Hotdish::VMs::IpPool.find_address?(1_i64, old.address).not_nil!.state.should eq("used")
    Hotdish::Jobs.find(job_id).not_nil!.log.should contain("isn't answering")
  end

  it "marks an interrupted delete failed so cleanup is offered" do
    host = VMSpec.setup
    VMSpec.seed_pool
    vm_id, create_job = provisioning_vm
    Hotdish.db.writer.exec("UPDATE vms SET status = 'deleting' WHERE id = ?", vm_id)
    Hotdish.db.writer.exec("UPDATE jobs SET status = 'succeeded' WHERE id = ?", create_job)
    Hotdish.db.writer.exec("INSERT INTO jobs (host_id, vm_id, vm_name, kind, status, actor) VALUES (1, ?, 'web01', 'vm.delete', 'running', 'josh')", vm_id)
    Hotdish::VMs::Reconciler.run_on_boot
    Hotdish::VMs::Repo.find!(vm_id).status.should eq("failed")
  end

  it "removes the vm an interrupted drill left running, and nothing else" do
    host = VMSpec.setup
    VMSpec.seed_pool
    host.add_domain("drill-web01-20261201")
    host.add_domain("drill-press")
    drill = Hotdish.db.writer.exec("INSERT INTO jobs (host_id, kind, status, actor, params) VALUES (1, 'drill', 'running', 'system', ?)", {drill_vm: "drill-web01-20261201"}.to_json).last_insert_id
    Hotdish::VMs::Reconciler.run_on_boot
    Hotdish::Jobs.find(drill).not_nil!.status.should eq("failed")
    host.calls.select(&.starts_with?("remove_domain")).should eq(["remove_domain drill-web01-20261201"])
  end

  it "leaves a drill vm alone while another drill with that name runs" do
    host = VMSpec.setup
    VMSpec.seed_pool
    host.add_domain("drill-web01-20261201")
    params = {drill_vm: "drill-web01-20261201"}.to_json
    Hotdish.db.writer.exec("INSERT INTO jobs (host_id, kind, status, actor, params) VALUES (1, 'drill', 'failed', 'system', ?)", params)
    Hotdish.db.writer.exec("INSERT INTO jobs (host_id, kind, status, actor, params) VALUES (1, 'drill', 'waiting', 'system', ?)", params)
    Hotdish::Backups::DrillLeftovers.sweep(1_i64)
    host.calls.none?(&.starts_with?("remove_domain")).should be_true
  end

  it "finishes an interrupted address removal when the guest already dropped it" do
    host = VMSpec.setup
    VMSpec.seed_pool
    main, extra = interrupted_removal(host)
    host.interfaces["web01"] = [Hotdish::HostTypes::GuestInterface.new("eth0", nil, [main])]
    Hotdish::VMs::Reconciler.run_on_boot
    Hotdish::VMs::IpPool.find_address?(1_i64, extra).not_nil!.state.should eq("free")
    host.filters.map(&.[2]).should eq([[main]])
  end

  it "lets a removed address back through the filter when the guest still uses it" do
    host = VMSpec.setup
    VMSpec.seed_pool
    main, extra = interrupted_removal(host)
    host.interfaces["web01"] = [Hotdish::HostTypes::GuestInterface.new("eth0", nil, [main, extra])]
    Hotdish::VMs::Reconciler.run_on_boot
    Hotdish::VMs::IpPool.find_address?(1_i64, extra).not_nil!.state.should eq("used")
    host.filters.map(&.[2].sort).should eq([[main, extra].sort])
  end

  it "leaves a removed address on record when the guest shows nothing it knows" do
    host = VMSpec.setup
    VMSpec.seed_pool
    _, extra = interrupted_removal(host)
    host.interfaces["web01"] = [Hotdish::HostTypes::GuestInterface.new("lo", nil, ["127.0.0.1"])]
    Hotdish::VMs::Reconciler.run_on_boot
    Hotdish::VMs::IpPool.find_address?(1_i64, extra).not_nil!.state.should eq("used")
    host.filters.should be_empty
  end
end

private def interrupted_job(host : VMSpec::StubHost, kind : String, phases : Array(String)) : {Hotdish::VMs::VM, Int64}
  vm, _ = Hotdish::VMs::Service.create(VMSpec.params("web01"), VMSpec.actor)
  VMSpec.wait_idle
  host.calls.clear
  host.execs.clear
  host.filters.clear
  host.written.clear
  job_id = Hotdish.db.writer.exec("INSERT INTO jobs (host_id, vm_id, vm_name, kind, status, actor) VALUES (1, ?, 'web01', ?, 'running', 'josh')", vm.id, kind).last_insert_id
  phases.each { |phase| Hotdish.db.writer.exec("INSERT INTO job_phases (job_id, phase, at) VALUES (?, ?, unixepoch())", job_id, phase) }
  {Hotdish::VMs::Repo.find!(vm.id), job_id}
end

describe "settling interrupted restarts, DNS changes and network takeovers" do
  it "starts a VM that a restart left switched off" do
    host = VMSpec.setup
    VMSpec.seed_pool
    _, job_id = interrupted_job(host, "vm.restart", ["shutting down web01"])
    host.power("web01", Hotdish::HostTypes::PowerAction::ForceOff)
    Hotdish::VMs::Reconciler.run_on_boot
    host.domain("web01").not_nil!.state.up?.should be_true
    Hotdish::Jobs.find(job_id).not_nil!.log.should contain("started it")
  end

  it "queues the restart again when the VM was still shutting down" do
    host = VMSpec.setup
    VMSpec.seed_pool
    interrupted_job(host, "vm.restart", ["waiting for web01 to finish shutting down"])
    Hotdish::VMs::Reconciler.run_on_boot
    VMSpec.wait_idle
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM jobs WHERE kind = 'vm.restart' AND status = 'succeeded'", as: Int64).should eq(1)
  end

  it "leaves a VM alone when its restart never got going" do
    host = VMSpec.setup
    VMSpec.seed_pool
    interrupted_job(host, "vm.restart", [] of String)
    host.power("web01", Hotdish::HostTypes::PowerAction::ForceOff)
    host.calls.clear
    Hotdish::VMs::Reconciler.run_on_boot
    host.calls.none?(&.starts_with?("power")).should be_true
  end

  it "writes the DNS servers on record back into the VM" do
    host = VMSpec.setup
    VMSpec.seed_pool
    vm, _ = interrupted_job(host, "vm.dns", ["writing the network config"])
    Hotdish::VMs::Reconciler.run_on_boot
    host.written.keys.should contain(Hotdish::VMs::Netplan::PATH)
    host.filters.map(&.[0]).should eq(["web01"])
    host.execs.should contain(["netplan", "apply"])
    Hotdish::VMs::Repo.find!(vm.id).name.should eq("web01")
  end

  it "puts the old network settings back when a takeover stopped partway" do
    host = VMSpec.setup
    VMSpec.seed_pool
    vm, _ = interrupted_job(host, "vm.take_network", ["switching web01's network settings, the old ones go to /etc/netplan.hotdish-backup"])
    Hotdish.db.writer.exec("UPDATE vms SET network_managed = 0 WHERE id = ?", vm.id)
    host.exec_handler = ->(argv : Array(String)) { Hotdish::HostTypes::ExecResult.new(0, argv[2]? == Hotdish::VMs::GuestScripts::NetworkMigration::PUT_BACK ? "restored\n" : "", "") }
    Hotdish::VMs::Reconciler.run_on_boot
    host.execs.map(&.[2]?).should contain(Hotdish::VMs::GuestScripts::NetworkMigration::PUT_BACK)
    host.execs.should contain(["netplan", "apply"])
    Hotdish::VMs::GuestNetwork.managed?(vm.id).should be_false
  end

  it "locks the traffic down again when the takeover had already finished" do
    host = VMSpec.setup
    VMSpec.seed_pool
    interrupted_job(host, "vm.take_network", ["switching web01's network settings, the old ones go to /etc/netplan.hotdish-backup"])
    Hotdish::VMs::Reconciler.run_on_boot
    host.filters.map(&.[0]).should eq(["web01"])
    host.execs.map(&.[2]?).should_not contain(Hotdish::VMs::GuestScripts::NetworkMigration::PUT_BACK)
  end
end
