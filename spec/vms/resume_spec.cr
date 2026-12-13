require "./support/all"

private def resumable_vm(name : String = "web01", kind : String = "vm.create", params : String = "{}") : {Int64, Int64}
  vm_id = Hotdish.db.writer.exec(
    "INSERT INTO vms (host_id, name, mac, image_id, vcpus, ram_mb, disk_gb, status) VALUES (1, ?, ?, 1, 2, 2048, 20, 'provisioning')",
    name, "52:54:00:aa:bb:#{name[-2..]}"
  ).last_insert_id
  Hotdish::VMs::IpPool.reserve(1_i64, vm_id)
  job_id = Hotdish.db.writer.exec(
    "INSERT INTO jobs (host_id, vm_id, vm_name, kind, status, params, actor, started_at) VALUES (1, ?, ?, ?, 'running', ?, 'josh', unixepoch())", vm_id, name, kind, params
  ).last_insert_id
  Hotdish::Jobs.remember_call(job_id, "abc123abc123abc1", "provision")
  {vm_id, job_id}
end

private def resume_with(job_id : Int64, outcome : Hotdish::Jobs::Resume::Outcome) : Nil
  job = Hotdish::Jobs.find(job_id).not_nil!
  handler = Hotdish::Jobs::Resume.handler?(job.kind).not_nil!
  Hotdish::Jobs.resume(job, handler) { |reporter| handler.finish.call(job, reporter, outcome) }
end

private def wait_finished(job_id : Int64) : Hotdish::Jobs::Job
  deadline = Time.instant + 5.seconds
  loop do
    job = Hotdish::Jobs.find(job_id).not_nil!
    return job if job.finished?
    raise "job #{job_id} never finished" if Time.instant > deadline
    sleep 10.milliseconds
  end
end

describe "picking vm jobs back up after a panel restart" do
  before_each do
    Hotdish::Jobs::Resume.reset!
    Hotdish::VMs::Service.install_resumers
  end

  after_each { Hotdish::Jobs::Resume.reset! }

  it "registers create and reinstall for the provision call" do
    Hotdish::Jobs::Resume.handler?("vm.create").not_nil!.methods.should eq(["provision"])
    Hotdish::Jobs::Resume.handler?("vm.reinstall").not_nil!.methods.should eq(["provision"])
  end

  it "finishes a create with the uuid the host reported and makes the vm ready" do
    host = VMSpec.setup
    VMSpec.seed_pool
    host.add_domain("web01")
    vm_id, job_id = resumable_vm
    resume_with(job_id, Hotdish::Jobs::Resume::Outcome.new(JSON::Any.new("uuid-web01")))
    Hotdish::VMs::Locks.busy?(1_i64, "web01").should be_true
    job = wait_finished(job_id)
    job.status.should eq("succeeded")
    vm = Hotdish::VMs::Repo.find!(vm_id)
    vm.status.should eq("ready")
    vm.uuid.should eq("uuid-web01")
    Hotdish::VMs::IpPool.address_for(vm_id).not_nil!.state.should eq("used")
    Hotdish.db.reader.query_one("SELECT result FROM audit_log WHERE action = 'vm.created' ORDER BY id DESC LIMIT 1", as: String).should eq("ok")
    Hotdish::VMs::Locks.busy?(1_i64, "web01").should be_false
    Hotdish::Jobs::Resume.holding?(job_id).should be_false
  end

  it "writes the created audit row with the ip of whoever started the create" do
    host = VMSpec.setup
    VMSpec.seed_pool
    host.add_domain("web01")
    _, job_id = resumable_vm
    Hotdish.db.writer.exec("UPDATE jobs SET source_ip = '203.0.113.9', token_name = 'ci' WHERE id = ?", job_id)
    resume_with(job_id, Hotdish::Jobs::Resume::Outcome.new(JSON::Any.new("uuid-web01")))
    wait_finished(job_id).status.should eq("succeeded")
    row = Hotdish.db.reader.query_one("SELECT actor, source_ip, token_name FROM audit_log WHERE action = 'vm.created' ORDER BY id DESC LIMIT 1", as: {String, String?, String?})
    row.should eq({"josh", "203.0.113.9", "ci"})
  end

  it "fails the create and the vm when the host reported an error" do
    VMSpec.setup
    VMSpec.seed_pool
    vm_id, job_id = resumable_vm
    resume_with(job_id, Hotdish::Jobs::Resume::Outcome.new(error: Hotdish::Host::Error.new("virt-install exploded")))
    job = wait_finished(job_id)
    job.status.should eq("failed")
    job.error.should eq("virt-install exploded")
    Hotdish::VMs::Repo.find!(vm_id).status.should eq("failed")
  end

  it "finishes a reinstall and makes the vm ready again" do
    host = VMSpec.setup
    VMSpec.seed_pool
    host.add_domain("web01")
    vm_id, job_id = resumable_vm(kind: "vm.reinstall", params: {image: "ubuntu-24.04", address: "10.0.0.2"}.to_json)
    Hotdish::VMs::IpPool.mark_used(Hotdish::VMs::IpPool.address_for(vm_id).not_nil!.id)
    resume_with(job_id, Hotdish::Jobs::Resume::Outcome.new(JSON::Any.new("uuid-new")))
    wait_finished(job_id).status.should eq("succeeded")
    vm = Hotdish::VMs::Repo.find!(vm_id)
    vm.status.should eq("ready")
    vm.uuid.should eq("uuid-new")
    Hotdish.db.reader.query_one("SELECT details FROM audit_log WHERE action = 'vm.reinstalled' ORDER BY id DESC LIMIT 1", as: String).should contain("uuid-new")
  end

  it "lets the extra addresses through after a create that outlived the panel" do
    host = VMSpec.setup
    VMSpec.seed_pool
    host.add_domain("web01")
    vm_id, job_id = resumable_vm
    Hotdish::VMs::IpPool.reserve(1_i64, vm_id, nil, false)
    resume_with(job_id, Hotdish::Jobs::Resume::Outcome.new(JSON::Any.new("uuid-web01")))
    wait_finished(job_id).status.should eq("succeeded")
    host.filters.last[2].size.should eq(2)
    host.written[Hotdish::VMs::Netplan::PATH][0].should contain("10.0.0.3/28")
  end

  it "leaves held jobs to the resume and reconciles them through the fallback" do
    VMSpec.setup
    VMSpec.seed_pool
    vm_id, job_id = resumable_vm
    Hotdish::Jobs::Resume.hold(job_id)
    Hotdish::VMs::Reconciler.run_on_boot
    Hotdish::Jobs.find(job_id).not_nil!.status.should eq("running")
    Hotdish::VMs::Repo.find!(vm_id).status.should eq("provisioning")
    Hotdish::VMs::Reconciler.reconcile_job(Hotdish::Jobs.find(job_id).not_nil!)
    Hotdish::Jobs.find(job_id).not_nil!.error.should eq("interrupted by restart")
    Hotdish::VMs::Repo.find!(vm_id).status.should eq("failed")
  end
end
