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

describe Hotdish::VMs::Reconciler do
  it "finishes a create when the domain is up and the agent answers" do
    host = VMSpec.setup
    VMSpec.seed_pool
    vm_id, job_id = provisioning_vm
    host.add_domain("web01")
    host.interfaces["web01"] = [Hotdish::HostTypes::GuestInterface.new("tailscale0", nil, ["100.70.1.2/32"])]
    Hotdish::VMs::Reconciler.run_on_boot
    vm = Hotdish::VMs::Repo.find!(vm_id)
    vm.status.should eq("ready")
    vm.uuid.should eq("uuid-web01")
    vm.tailscale_ip.should eq("100.70.1.2")
    Hotdish::VMs::IpPool.address_for(vm_id).not_nil!.state.should eq("used")
    job = Hotdish::Jobs.find(job_id).not_nil!
    job.status.should eq("succeeded")
    job.log.should contain("finished")
  end

  it "fails the job and the VM when the agent doesn't answer" do
    host = VMSpec.setup
    VMSpec.seed_pool
    vm_id, job_id = provisioning_vm
    host.add_domain("web01")
    host.agent_alive = false
    Hotdish::VMs::Reconciler.run_on_boot
    Hotdish::VMs::Repo.find!(vm_id).status.should eq("failed")
    job = Hotdish::Jobs.find(job_id).not_nil!
    job.status.should eq("failed")
    job.error.should eq("interrupted by restart")
    Hotdish::VMs::IpPool.address_for(vm_id).not_nil!.state.should eq("reserved")
  end

  it "fails the job when the domain is gone or stopped" do
    host = VMSpec.setup
    VMSpec.seed_pool
    first_vm, first_job = provisioning_vm("web01")
    second_vm, second_job = provisioning_vm("web02")
    host.add_domain("web02", Hotdish::HostTypes::DomainState::ShutOff)
    Hotdish::VMs::Reconciler.run_on_boot
    {first_vm, second_vm}.each { |id| Hotdish::VMs::Repo.find!(id).status.should eq("failed") }
    {first_job, second_job}.each { |id| Hotdish::Jobs.find(id).not_nil!.status.should eq("failed") }
  end

  it "fails the job when the host isn't registered" do
    VMSpec.setup
    Hotdish::Hosts.clear
    VMSpec.seed_pool
    vm_id, job_id = provisioning_vm
    Hotdish::VMs::Reconciler.run_on_boot
    Hotdish::VMs::Repo.find!(vm_id).status.should eq("failed")
    Hotdish::Jobs.find(job_id).not_nil!.error.should eq("interrupted by restart")
  end

  it "fails interrupted jobs of other kinds without touching a ready VM" do
    host = VMSpec.setup
    VMSpec.seed_pool
    vm_id, _ = provisioning_vm
    Hotdish.db.writer.exec("UPDATE vms SET status = 'ready' WHERE id = ?", vm_id)
    other = Hotdish.db.writer.exec("INSERT INTO jobs (host_id, vm_id, vm_name, kind, status, actor) VALUES (1, ?, 'web01', 'backup.run', 'queued', 'system')", vm_id).last_insert_id
    Hotdish.db.writer.exec("UPDATE jobs SET status = 'succeeded' WHERE kind = 'vm.create'")
    Hotdish::VMs::Reconciler.run_on_boot
    Hotdish::Jobs.find(other).not_nil!.status.should eq("failed")
    Hotdish::VMs::Repo.find!(vm_id).status.should eq("ready")
  end

  it "frees a reserved address left by an interrupted ip change" do
    VMSpec.setup
    VMSpec.seed_pool
    vm_id, _ = provisioning_vm
    Hotdish.db.writer.exec("UPDATE vms SET status = 'ready' WHERE id = ?", vm_id)
    Hotdish.db.writer.exec("UPDATE jobs SET status = 'succeeded'")
    Hotdish::VMs::IpPool.mark_used(Hotdish::VMs::IpPool.address_for(vm_id).not_nil!.id)
    pending = Hotdish::VMs::IpPool.reserve(1_i64, vm_id)
    Hotdish.db.writer.exec("INSERT INTO jobs (host_id, vm_id, vm_name, kind, status, actor) VALUES (1, ?, 'web01', 'vm.change_ip', 'running', 'josh')", vm_id)
    Hotdish::VMs::Reconciler.run_on_boot
    Hotdish::VMs::IpPool.find_address?(1_i64, pending.address).not_nil!.state.should eq("free")
    Hotdish::VMs::IpPool.address_for(vm_id).not_nil!.state.should eq("used")
  end
end
