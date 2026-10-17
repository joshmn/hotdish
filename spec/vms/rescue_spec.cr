require "./support/all"

class RescueHost < VMSpec::StubHost
  getter rescue_specs = [] of Hotdish::HostTypes::RescueSpec
  getter leaves = [] of {String, String?, Bool}
  property enter_error : String? = nil
  property leave_error : String? = nil

  def rescue_enter(name : String, spec : RescueSpec, reporter : Hotdish::Jobs::Reporter) : String
    @calls << "rescue_enter #{name}"
    @rescue_specs << spec
    raise Hotdish::Host::Error.new("#{name} is still running") if domain(name).try(&.state.up?)
    if message = @enter_error
      raise Hotdish::Host::Error.new(message)
    end
    add_domain(name, DomainState::Running, "uuid-#{name}")
    "<domain><name>#{name}</name></domain>"
  end

  def rescue_boot(name : String, spec : RescueSpec, reporter : Hotdish::Jobs::Reporter) : Nil
    @calls << "rescue_boot #{name}"
    @rescue_specs << spec
  end

  def rescue_leave(name : String, domain_xml : String?, start : Bool, reporter : Hotdish::Jobs::Reporter) : Nil
    @calls << "rescue_leave #{name}"
    @leaves << {name, domain_xml, start}
    if message = @leave_error
      raise Hotdish::Host::Error.new(message)
    end
  end
end

private def rescue_vm(host : RescueHost, protect : Bool = false) : Hotdish::VMs::VM
  VMSpec.seed_pool
  vm, _ = Hotdish::VMs::Service.create(VMSpec.params("web01", protect: protect), VMSpec.actor)
  VMSpec.wait_idle
  host.calls.clear
  Hotdish::VMs::Repo.find!(vm.id)
end

private def vm_rescue : Hotdish::VMs::Rescue.class
  Hotdish::VMs::Rescue
end

describe Hotdish::VMs::Rescue do
  it "won't shut a running VM down without being told it's fine" do
    host = VMSpec.setup(RescueHost.new)
    vm = rescue_vm(host)
    error = expect_raises(Hotdish::VMs::ValidationError) { vm_rescue.enter(vm, false, VMSpec.actor) }
    error.message.to_s.should contain("web01 is running")
    host.calls.should be_empty
    Hotdish::VMs::Repo.find!(vm.id).status.should eq("ready")
    Hotdish.db.reader.scalar("SELECT COUNT(*) FROM audit_log WHERE action = 'vm.rescue' AND result = 'failed'").as(Int64).should eq(1)
  end

  it "won't shut a protected VM down, but rescues it once it is off" do
    host = VMSpec.setup(RescueHost.new)
    vm = rescue_vm(host, protect: true)
    expect_raises(Hotdish::VMs::ProtectedError, /protected/) { vm_rescue.enter(vm, true, VMSpec.actor) }
    host.add_domain("web01", Hotdish::HostTypes::DomainState::ShutOff)
    vm_rescue.enter(vm, false, VMSpec.actor)
    VMSpec.wait_idle
    Hotdish::VMs::Repo.find!(vm.id).status.should eq("rescue")
    host.calls.none?(&.starts_with?("power")).should be_true
  end

  it "shuts the VM down, boots the rescue system and keeps the state" do
    host = VMSpec.setup(RescueHost.new)
    VMSpec.seed_key
    vm = rescue_vm(host)
    job_id = vm_rescue.enter(vm, true, VMSpec.actor)
    Hotdish::VMs::Repo.find!(vm.id).status.should eq("rescue")
    VMSpec.wait_idle
    Hotdish::Jobs.find(job_id).not_nil!.status.should eq("succeeded")
    host.calls.should eq(["power web01 shutdown", "rescue_enter web01"])
    spec = host.rescue_specs.first
    spec.username.should eq(vm.username)
    spec.password.should match(/\A[a-z2-9]{4}(-[a-z2-9]{4}){3}\z/)
    spec.ssh_keys.any?(&.includes?("laptop")).should be_true
    spec.network.not_nil!.mac.should eq(vm.mac)
    spec.network.not_nil!.address.should eq(vm.ip_address)
    spec.image.arch.should eq("amd64")
    session = vm_rescue.find?(vm.id).not_nil!
    session.phase.should eq("ready")
    session.was_running.should be_true
    vm_rescue.password(vm.id).should eq(spec.password)
    stored = Hotdish.db.reader.query_one("SELECT password FROM vm_rescues WHERE vm_id = ?", vm.id, as: String)
    stored.should_not contain(spec.password)
    Hotdish.db.reader.query_one("SELECT domain_xml FROM vm_rescues WHERE vm_id = ?", vm.id, as: String?).to_s.should contain("<name>web01</name>")
    Hotdish.db.reader.scalar("SELECT COUNT(*) FROM audit_log WHERE action = 'vm.rescued' AND result = 'ok'").as(Int64).should eq(1)
  end

  it "blocks other changes while in rescue with a plain reason" do
    host = VMSpec.setup(RescueHost.new)
    vm = rescue_vm(host)
    vm.protected?.should be_false
    vm_rescue.enter(vm, true, VMSpec.actor)
    VMSpec.wait_idle
    current = Hotdish::VMs::Repo.find!(vm.id)
    expect_raises(Hotdish::VMs::Error, "web01 is in rescue mode. Leave rescue mode first") { Hotdish::VMs::Service.start(current, VMSpec.actor) }
    expect_raises(Hotdish::VMs::Error, /rescue mode/) { Hotdish::VMs::Service.resize(current, 4, nil, nil, false, VMSpec.actor) }
    expect_raises(Hotdish::VMs::Error, /Leave rescue mode first, then delete it/) { Hotdish::VMs::Service.delete(current, "web01", VMSpec.actor) }
    expect_raises(Hotdish::VMs::Error, /rescue mode/) { vm_rescue.enter(current, true, VMSpec.actor) }
  end

  it "leaves rescue, starts the VM and forgets the session" do
    host = VMSpec.setup(RescueHost.new)
    vm = rescue_vm(host)
    vm_rescue.enter(vm, true, VMSpec.actor)
    VMSpec.wait_idle
    Hotdish::VMs::Repo.set_desired_state(vm.id, "stopped")
    job_id = vm_rescue.leave(Hotdish::VMs::Repo.find!(vm.id), VMSpec.actor)
    VMSpec.wait_idle
    Hotdish::Jobs.find(job_id).not_nil!.status.should eq("succeeded")
    host.leaves.should eq([{"web01", "<domain><name>web01</name></domain>", true}])
    current = Hotdish::VMs::Repo.find!(vm.id)
    current.status.should eq("ready")
    current.desired_state.should eq("running")
    vm_rescue.find?(vm.id).should be_nil
    Hotdish.db.reader.scalar("SELECT COUNT(*) FROM audit_log WHERE action = 'vm.rescue_left' AND result = 'ok'").as(Int64).should eq(1)
  end

  it "refuses to leave or reboot a VM that isn't in rescue" do
    host = VMSpec.setup(RescueHost.new)
    vm = rescue_vm(host)
    expect_raises(Hotdish::VMs::Error, "web01 isn't in rescue mode") { vm_rescue.leave(vm, VMSpec.actor) }
    expect_raises(Hotdish::VMs::Error, "web01 isn't in rescue mode") { vm_rescue.boot(vm, VMSpec.actor) }
  end

  it "boots the rescue system again with the same password" do
    host = VMSpec.setup(RescueHost.new)
    vm = rescue_vm(host)
    vm_rescue.enter(vm, true, VMSpec.actor)
    VMSpec.wait_idle
    vm_rescue.boot(Hotdish::VMs::Repo.find!(vm.id), VMSpec.actor)
    VMSpec.wait_idle
    host.calls.last.should eq("rescue_boot web01")
    host.rescue_specs[1].password.should eq(host.rescue_specs[0].password)
    vm_rescue.find?(vm.id).not_nil!.phase.should eq("ready")
  end

  it "puts the VM back and starts it when the rescue system doesn't come up" do
    host = VMSpec.setup(RescueHost.new)
    vm = rescue_vm(host)
    host.enter_error = "the rescue system boots from the ubuntu image, and that image isn't on local yet"
    job_id = vm_rescue.enter(vm, true, VMSpec.actor)
    VMSpec.wait_idle
    Hotdish::Jobs.find(job_id).not_nil!.status.should eq("failed")
    host.leaves.should eq([{"web01", nil, true}])
    Hotdish::VMs::Repo.find!(vm.id).status.should eq("ready")
    vm_rescue.find?(vm.id).should be_nil
    Hotdish.db.reader.scalar("SELECT COUNT(*) FROM audit_log WHERE action = 'vm.rescued' AND result = 'failed'").as(Int64).should eq(1)
  end

  it "stays in rescue with the reason when putting it back also fails" do
    host = VMSpec.setup(RescueHost.new)
    vm = rescue_vm(host)
    host.enter_error = "start failed"
    host.leave_error = "define failed"
    vm_rescue.enter(vm, true, VMSpec.actor)
    VMSpec.wait_idle
    Hotdish::VMs::Repo.find!(vm.id).status.should eq("rescue")
    session = vm_rescue.find?(vm.id).not_nil!
    session.phase.should eq("stuck")
    session.error.to_s.should contain("start failed")
    session.error.to_s.should contain("define failed")
    host.leave_error = nil
    vm_rescue.leave(Hotdish::VMs::Repo.find!(vm.id), VMSpec.actor)
    VMSpec.wait_idle
    Hotdish::VMs::Repo.find!(vm.id).status.should eq("ready")
  end

  it "keeps a stuck leave in rescue so it can be tried again" do
    host = VMSpec.setup(RescueHost.new)
    vm = rescue_vm(host)
    vm_rescue.enter(vm, true, VMSpec.actor)
    VMSpec.wait_idle
    host.leave_error = "web01's disk is missing"
    vm_rescue.leave(Hotdish::VMs::Repo.find!(vm.id), VMSpec.actor)
    VMSpec.wait_idle
    Hotdish::VMs::Repo.find!(vm.id).status.should eq("rescue")
    vm_rescue.find?(vm.id).not_nil!.error.to_s.should contain("disk is missing")
  end

  it "marks an interrupted rescue job as stuck after a panel restart" do
    host = VMSpec.setup(RescueHost.new)
    vm = rescue_vm(host)
    vm_rescue.enter(vm, true, VMSpec.actor)
    VMSpec.wait_idle
    Hotdish.db.writer.exec("UPDATE vm_rescues SET phase = 'entering' WHERE vm_id = ?", vm.id)
    job_id = Hotdish.db.writer.exec(
      "INSERT INTO jobs (kind, host_id, vm_id, vm_name, actor, status, created_at, started_at) VALUES ('vm.rescue', 1, ?, 'web01', 'josh', 'running', unixepoch() - 7200, unixepoch() - 7200)", vm.id
    ).last_insert_id
    Hotdish::VMs::Reconciler.boot_at = Time.utc.to_unix
    Hotdish::VMs::Reconciler.run_on_boot
    Hotdish::Jobs.find(job_id).not_nil!.status.should eq("failed")
    Hotdish::VMs::Repo.find!(vm.id).status.should eq("rescue")
    session = vm_rescue.find?(vm.id).not_nil!
    session.phase.should eq("stuck")
    session.error.should eq(Hotdish::VMs::Rescue::INTERRUPTED)
  end

  it "refuses hosts it can't boot a rescue system on" do
    host = VMSpec.setup(RescueHost.new)
    vm = rescue_vm(host)
    host.arch = "riscv64"
    expect_raises(Hotdish::VMs::Error, /amd64 and arm64/) { vm_rescue.enter(vm, true, VMSpec.actor) }
  end

  it "picks the image that matches the host" do
    host = VMSpec.setup(RescueHost.new)
    vm = rescue_vm(host)
    host.arch = "arm64"
    vm_rescue.rescue_image(vm, host).arch.should eq("arm64")
  end

  it "never boots a custom image as the rescue system" do
    host = VMSpec.setup(RescueHost.new)
    vm = rescue_vm(host)
    custom = Hotdish::VMs::CustomImages.add(Hotdish::VMs::CustomImages::Input.new("Golden", "https://images.example.com/golden.img", "a" * 64, "amd64", "ubuntu"), VMSpec.actor)
    custom.family.should eq("ubuntu")
    Hotdish.db.writer.exec("UPDATE vms SET image_id = ? WHERE id = ?", custom.id, vm.id)
    current = Hotdish::VMs::Repo.find!(vm.id)
    vm_rescue.rescue_image(current, host).name.should eq("ubuntu-24.04")
    Hotdish::VMs::Systems.set_default("custom-golden", VMSpec.actor)
    vm_rescue.rescue_image(current, host).name.should eq("ubuntu-24.04")
  end

  it "won't start rescue while the VM is moving" do
    host = VMSpec.setup(RescueHost.new)
    vm = rescue_vm(host)
    Hotdish.db.writer.exec("INSERT INTO vm_moves (vm_id, vm_name, source_host_id, target_host_id, state) VALUES (?, ?, ?, ?, 'running')", vm.id, vm.name, vm.host_id, vm.host_id)
    expect_raises(Hotdish::VMs::Error, /moving to another host/) { vm_rescue.enter(vm, true, VMSpec.actor) }
    host.calls.should be_empty
  end

  it "keeps the rescue password out of logs and error text" do
    host = VMSpec.setup(RescueHost.new)
    VMSpec.seed_key
    vm = rescue_vm(host)
    vm_rescue.enter(vm, true, VMSpec.actor)
    VMSpec.wait_idle
    spec = host.rescue_specs.first
    spec.inspect.should_not contain(spec.password)
    spec.to_s.should_not contain(spec.password)
    spec.to_json.should contain(spec.password)
  end
end
