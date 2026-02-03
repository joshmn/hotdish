require "./rigs"

module ReattachSpec
  SPEC_JSON = %({"name":"db01","vcpus":1,"ram_mb":512,"disk_gb":5,"image":{"name":"i","path":"/p","osinfo":"o","family":"ubuntu","arch":"amd64","username":"u","guest_agent_package":"qemu-guest-agent"},"network":{"bridge":"br0","mac":"52:54:00:00:00:01","address":"10.0.0.2","prefix":24,"gateway":"10.0.0.1","dns":["1.1.1.1"]},"username":"u","ssh_keys":[],"hotdish_public_key":"k","tailscale_auth_key":null,"startup_scripts":[],"virt_type":"kvm"})

  class_getter lost = [] of Int64

  def self.setup : Nil
    Hotdish::Jobs::Resume.reset!
    Hotdish::Remote::Reattach.reconnect_window = 5.seconds
    Hotdish::Remote::Reattach.poll = 20.milliseconds
    Hotdish::Remote::RemoteHost.await_poll = 200.milliseconds
    @@lost.clear
    finish = ->(job : Hotdish::Jobs::Job, reporter : Hotdish::Jobs::DatabaseReporter, outcome : Hotdish::Jobs::Resume::Outcome) do
      uuid = outcome.value!.as_s
      Hotdish.db.writer.exec("UPDATE vms SET uuid = ?, status = 'ready' WHERE id = ?", uuid, job.vm_id)
      reporter.log("#{job.vm_name} is ready")
      nil
    end
    lost = ->(job : Hotdish::Jobs::Job) { @@lost << job.id; nil }
    Hotdish::Jobs::Resume.register("vm.create", Hotdish::Jobs::Resume::Handler.new(["provision"], finish, lost: lost))
  end

  def self.teardown : Nil
    Hotdish::Jobs::Resume.reset!
    Hotdish::Remote::Reattach.reconnect_window = 30.minutes
    Hotdish::Remote::Reattach.poll = 1.second
    Hotdish::Remote::RemoteHost.await_poll = 30.seconds
  end

  def self.vm(host_id : Int64) : Int64
    id = SpecSupport.add_vm(host_id, "db01")
    Hotdish.db.writer.exec("UPDATE vms SET status = 'provisioning' WHERE id = ?", id)
    id
  end

  def self.job(host_id : Int64, kind : String = "vm.create", vm_id : Int64? = nil, vm_name : String? = "db01", params : String = "{}") : Int64
    Hotdish.db.writer.exec(<<-SQL, host_id, vm_id, vm_name, kind, params).last_insert_id
      INSERT INTO jobs (host_id, vm_id, vm_name, kind, status, params, actor, created_at, started_at)
      VALUES (?, ?, ?, ?, 'running', ?, 'josh', unixepoch() - 60, unixepoch() - 60)
      SQL
  end

  def self.status(job_id : Int64) : String
    Hotdish::Jobs.find(job_id).not_nil!.status
  end

  def self.log(job_id : Int64) : String
    Hotdish::Jobs.find(job_id).not_nil!.log
  end

  def self.vm_row(vm_id : Int64) : {String?, String}
    Hotdish.db.reader.query_one("SELECT uuid, status FROM vms WHERE id = ?", vm_id, as: {String?, String})
  end

  def self.start_provision(rig : LoopRig, job_id : Int64) : Channel(Nil)
    gate = Channel(Nil).new
    rig.agent.host.provision_gate = gate
    spec = Hotdish::HostTypes::ProvisionSpec.from_json(SPEC_JSON)
    remote = rig.remote
    reporter = Hotdish::Jobs::DatabaseReporter.new(job_id)
    spawn do
      begin
        remote.provision(spec, reporter)
      rescue
      end
    end
    SpecSupport.eventually(5.seconds) { Hotdish::Jobs.remote_call(job_id) && rig.agent.client.dispatcher.running_jobs == 1 }
    gate
  end

  def self.release(gate : Channel(Nil)) : Nil
    select
    when gate.send(nil)
    when timeout(5.seconds)
      raise "the agent never got to the gate"
    end
  end
end

describe Hotdish::Remote::Reattach do
  before_each { ReattachSpec.setup }
  after_each { ReattachSpec.teardown }

  it "persists the call id of a long remote call on the job" do
    rig = LoopRig.new
    rig.start
    rig.settle
    vm_id = ReattachSpec.vm(rig.host_id)
    job_id = ReattachSpec.job(rig.host_id, vm_id: vm_id)
    gate = ReattachSpec.start_provision(rig, job_id)
    call = Hotdish::Jobs.remote_call(job_id).not_nil!
    call[1].should eq("provision")
    rig.remote.call_state(call[0]).state.should eq("running")
    rig.remote.call_state("nope").state.should eq("unknown")
    ReattachSpec.release(gate)
    SpecSupport.eventually(5.seconds) { rig.remote.call_state(call[0]).state == "done" }
    rig.remote.call_state(call[0]).response.not_nil!.should contain("uuid-db01")
  end

  it "picks a vm create back up after the panel restarts and finishes it when the agent does" do
    rig = LoopRig.new
    rig.start
    rig.settle
    vm_id = ReattachSpec.vm(rig.host_id)
    job_id = ReattachSpec.job(rig.host_id, vm_id: vm_id)
    gate = ReattachSpec.start_provision(rig, job_id)

    rig.restart_panel
    Hotdish::Remote::Reattach.adopt_on_boot.should eq(1)
    Hotdish::Jobs::Resume.holding?(job_id).should be_true
    ReattachSpec.status(job_id).should eq("running")
    SpecSupport.eventually { ReattachSpec.log(job_id).includes?("waiting for rack to reconnect") }

    rig.start
    rig.settle
    SpecSupport.eventually(5.seconds) { rig.remote.reporter?(job_id) }
    ReattachSpec.status(job_id).should eq("running")
    ReattachSpec.release(gate)

    SpecSupport.eventually(5.seconds) { ReattachSpec.status(job_id) == "succeeded" }
    ReattachSpec.vm_row(vm_id).should eq({"uuid-db01", "ready"})
    log = ReattachSpec.log(job_id)
    log.should contain("the panel restarted, so it's picking this job back up from rack")
    log.should contain("done")
    log.should contain("rack finished provision")
    log.should contain("db01 is ready")
    Hotdish::Jobs::Resume.holding?(job_id).should be_false
    ReattachSpec.lost.should be_empty
  end

  it "uses the stored answer when the agent finished while the panel was down" do
    rig = LoopRig.new
    rig.start
    rig.settle
    vm_id = ReattachSpec.vm(rig.host_id)
    job_id = ReattachSpec.job(rig.host_id, vm_id: vm_id)
    gate = ReattachSpec.start_provision(rig, job_id)

    rig.restart_panel
    Hotdish::Remote::Reattach.adopt_on_boot.should eq(1)
    ReattachSpec.release(gate)
    SpecSupport.eventually(5.seconds) { rig.agent.client.dispatcher.running_jobs == 0 }

    rig.start
    rig.settle
    SpecSupport.eventually(5.seconds) { ReattachSpec.status(job_id) == "succeeded" }
    ReattachSpec.vm_row(vm_id).should eq({"uuid-db01", "ready"})
    Hotdish::Jobs.find(job_id).not_nil!.error.should be_nil
  end

  it "falls back to interrupted when the agent has no record of the call" do
    rig = LoopRig.new
    vm_id = ReattachSpec.vm(rig.host_id)
    job_id = ReattachSpec.job(rig.host_id, vm_id: vm_id)
    Hotdish::Jobs.remember_call(job_id, "deadbeefdeadbeef", "provision")

    Hotdish::Remote::Reattach.adopt_on_boot.should eq(1)
    rig.start
    rig.settle
    SpecSupport.eventually(5.seconds) { ReattachSpec.status(job_id) == "failed" }
    job = Hotdish::Jobs.find(job_id).not_nil!
    job.error.should eq("interrupted by restart")
    job.log.should contain("rack has no record of the provision it was running")
    job.log.should contain("couldn't pick this job back up, so it's marked interrupted")
    ReattachSpec.lost.should eq([job_id])
    ReattachSpec.vm_row(vm_id).should eq({nil, "provisioning"})
  end

  it "falls back to interrupted when the agent is too old to answer" do
    rig = LoopRig.new
    rig.agent.client.dispatcher.call_status = ->(_id : String) { raise Hotdish::Host::Error.new("unknown method call_status") }
    vm_id = ReattachSpec.vm(rig.host_id)
    job_id = ReattachSpec.job(rig.host_id, vm_id: vm_id)
    Hotdish::Jobs.remember_call(job_id, "deadbeefdeadbeef", "provision")

    Hotdish::Remote::Reattach.adopt_on_boot.should eq(1)
    rig.start
    rig.settle
    SpecSupport.eventually(5.seconds) { ReattachSpec.status(job_id) == "failed" }
    job = Hotdish::Jobs.find(job_id).not_nil!
    job.error.should eq("interrupted by restart")
    job.log.should contain("older agent")
    ReattachSpec.lost.should eq([job_id])
  end

  it "falls back to interrupted when the agent restarted mid call" do
    rig = LoopRig.new
    vm_id = ReattachSpec.vm(rig.host_id)
    job_id = ReattachSpec.job(rig.host_id, vm_id: vm_id)
    Hotdish::Jobs.remember_call(job_id, "cafecafecafecafe", "provision")
    rig.agent.client.commands.claim("cafecafecafecafe")
    rig.agent.client.commands.interrupt_pending

    Hotdish::Remote::Reattach.adopt_on_boot.should eq(1)
    rig.start
    rig.settle
    SpecSupport.eventually(5.seconds) { ReattachSpec.status(job_id) == "failed" }
    ReattachSpec.log(job_id).should contain("rack restarted during provision")
    ReattachSpec.lost.should eq([job_id])
  end

  it "gives up when the host doesn't reconnect in time" do
    Hotdish::Remote::Reattach.reconnect_window = 200.milliseconds
    host_id = SpecSupport.add_remote_host("rack")
    job_id = ReattachSpec.job(host_id)
    Hotdish::Jobs.remember_call(job_id, "deadbeefdeadbeef", "provision")

    Hotdish::Remote::Reattach.adopt_on_boot.should eq(1)
    SpecSupport.eventually(5.seconds) { ReattachSpec.status(job_id) == "failed" }
    job = Hotdish::Jobs.find(job_id).not_nil!
    job.error.should eq("interrupted by restart")
    job.log.should contain("rack didn't reconnect within 1 second after the panel restarted")
    Hotdish::Jobs::Resume.holding?(job_id).should be_false
  end

  it "leaves jobs it can't resume to the reconciler and says so" do
    host_id = SpecSupport.add_remote_host("rack")
    unknown = ReattachSpec.job(host_id, kind: "host.apt_upgrade", vm_name: nil)
    no_call = ReattachSpec.job(host_id)
    wrong_step = ReattachSpec.job(host_id)
    Hotdish::Jobs.remember_call(wrong_step, "deadbeefdeadbeef", "delete_all_snapshots")

    Hotdish::Remote::Reattach.adopt_on_boot.should eq(0)
    ReattachSpec.log(unknown).should contain("the panel restarted, and host.apt_upgrade jobs can't be picked back up")
    ReattachSpec.log(no_call).should contain("the panel restarted in the middle of a step it can't pick back up")
    ReattachSpec.log(wrong_step).should contain("the panel restarted in the middle of a step it can't pick back up")
    [unknown, no_call, wrong_step].each do |id|
      Hotdish::Jobs::Resume.holding?(id).should be_false
      ReattachSpec.status(id).should eq("running")
    end
  end

  it "ignores the agent's status event for a job it is picking back up" do
    host_id = SpecSupport.add_remote_host("rack")
    job_id = ReattachSpec.job(host_id)
    Hotdish::Jobs.remember_call(job_id, "deadbeefdeadbeef", "provision")
    Hotdish::Remote::Reattach.reconnect_window = 1.second
    Hotdish::Remote::Reattach.adopt_on_boot.should eq(1)
    applier = Hotdish::Remote::EventApplier.new(host_id, "rack")
    payload = Hotdish::Remote::Protocol::JobEvent.new("status", job_id, status: "succeeded", result: JSON::Any.new("uuid-db01"))
    applier.apply(Hotdish::Remote::Protocol.event(7_i64, "job", payload))
    ReattachSpec.status(job_id).should eq("running")
    SpecSupport.eventually(5.seconds) { ReattachSpec.status(job_id) == "failed" }
  end

  it "picks an agent update back up and finishes when the host is on the new version" do
    Hotdish::Remote::Controller.install_resumers
    rig = LoopRig.new
    job_id = ReattachSpec.job(rig.host_id, kind: "host.agent_upgrade", vm_name: nil, params: {version: Hotdish::VERSION}.to_json)

    Hotdish::Remote::Reattach.adopt_on_boot.should eq(1)
    rig.start
    rig.settle
    SpecSupport.eventually(5.seconds) { ReattachSpec.status(job_id) == "succeeded" }
    log = ReattachSpec.log(job_id)
    log.should contain("the panel restarted, so it's picking this job back up from rack")
    log.should contain("rack is already on #{Hotdish::VERSION}")
  end
end

describe Hotdish::Remote::Agent::CommandStore do
  it "reports whether a call is running, done or unknown" do
    store = Hotdish::Remote::Agent::CommandStore.new(SpecSupport.agent_database)
    store.state("a").state.should eq("unknown")
    store.claim("a")
    store.state("a").state.should eq("running")
    store.finish("a", %({"type":"res","id":"a","result":"x"}))
    done = store.state("a")
    done.state.should eq("done")
    done.response.should eq(%({"type":"res","id":"a","result":"x"}))
  end

  it "keeps running calls past the retention window and marks them with a restart code" do
    store = Hotdish::Remote::Agent::CommandStore.new(SpecSupport.agent_database)
    store.claim("a", 100_i64)
    store.purge(100_i64 + 48 * 3600).should eq(0)
    store.state("a").state.should eq("running")
    store.interrupt_pending
    frame = Hotdish::Remote::Protocol.parse(store.state("a").response.not_nil!)
    frame.as(Hotdish::Remote::Protocol::ErrorFrame).code.should eq("agent_restarted")
  end
end

describe Hotdish::Remote::Agent::Dispatcher do
  it "names the jobs that block an update" do
    rig = LoopRig.new
    rig.start
    rig.settle
    gate = Channel(Nil).new
    rig.agent.host.provision_gate = gate
    spec = Hotdish::HostTypes::ProvisionSpec.from_json(ReattachSpec::SPEC_JSON)
    remote = rig.remote
    spawn do
      begin
        remote.provision(spec, Hotdish::Jobs::MemoryReporter.new)
      rescue
      end
    end
    SpecSupport.eventually(5.seconds) { rig.agent.client.dispatcher.running_jobs == 1 }
    error = expect_raises(Hotdish::Host::Error) { rig.remote.self_upgrade("9.9.9") }
    error.message.not_nil!.should contain("still running on this host (provision db01")
    ReattachSpec.release(gate)
  end
end
