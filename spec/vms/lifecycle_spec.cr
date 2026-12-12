require "./support/all"

private def make_vm(host : VMSpec::StubHost, name : String = "web01", protect : Bool = false) : Hotdish::VMs::VM
  vm, _ = Hotdish::VMs::Service.create(VMSpec.params(name, protect: protect), VMSpec.actor)
  VMSpec.wait_idle
  host.calls.clear
  Hotdish::VMs::Repo.find!(vm.id)
end

class FailingRemove < VMSpec::StubHost
  def remove_domain(name : String) : Nil
    raise Hotdish::Host::Error.new("libvirt said no")
  end
end

private def service : Hotdish::VMs::Service.class
  Hotdish::VMs::Service
end

describe Hotdish::VMs::Service do
  describe "power" do
    it "starts, reboots and stops and tracks the desired state" do
      host = VMSpec.setup
      VMSpec.seed_pool
      vm = make_vm(host)
      service.stop(vm, VMSpec.actor)
      host.calls.should contain("power web01 shutdown")
      Hotdish::VMs::Repo.find!(vm.id).desired_state.should eq("stopped")
      service.start(vm, VMSpec.actor)
      host.calls.should contain("power web01 start")
      Hotdish::VMs::Repo.find!(vm.id).desired_state.should eq("running")
      service.reboot(vm, VMSpec.actor)
      host.calls.should contain("power web01 reboot")
      service.force_off(vm, VMSpec.actor)
      host.calls.should contain("power web01 forceoff")
      Hotdish::VMs::Repo.find!(vm.id).desired_state.should eq("stopped")
    end

    it "refuses stop and force off while protected but allows start and reboot" do
      host = VMSpec.setup
      VMSpec.seed_pool
      vm = make_vm(host, protect: true)
      expect_raises(Hotdish::VMs::ProtectedError, /protected/) { service.stop(vm, VMSpec.actor) }
      expect_raises(Hotdish::VMs::ProtectedError) { service.force_off(vm, VMSpec.actor) }
      host.calls.should be_empty
      Hotdish::VMs::Repo.find!(vm.id).desired_state.should eq("running")
      service.reboot(vm, VMSpec.actor)
      service.start(vm, VMSpec.actor)
      host.calls.size.should eq(2)
      Hotdish.db.reader.scalar("SELECT COUNT(*) FROM audit_log WHERE action = 'vm.stop' AND result = 'failed'").as(Int64).should eq(1)
    end

    it "reloads protection instead of trusting a stale record" do
      host = VMSpec.setup
      VMSpec.seed_pool
      stale = make_vm(host, protect: false)
      service.set_protected(stale, true, nil, VMSpec.actor)
      expect_raises(Hotdish::VMs::ProtectedError) { service.stop(stale, VMSpec.actor) }
    end

    it "refuses power operations on a VM that isn't ready" do
      host = VMSpec.setup
      VMSpec.seed_pool
      host.provision_error = "nope"
      vm, _ = Hotdish::VMs::Service.create(VMSpec.params("web01"), VMSpec.actor)
      VMSpec.wait_idle
      expect_raises(Hotdish::VMs::Error, /failed to create/) { service.start(vm, VMSpec.actor) }
    end

    it "reports host errors as VMs errors and restores the desired state" do
      host = VMSpec.setup
      VMSpec.seed_pool
      vm = make_vm(host)
      host.domains.delete("web01")
      expect_raises(Hotdish::VMs::Error, /no domain/) { service.stop(vm, VMSpec.actor) }
      Hotdish::VMs::Repo.find!(vm.id).desired_state.should eq("running")
    end
  end

  describe "busy" do
    it "fails fast instead of blocking when another operation holds the VM" do
      host = VMSpec.setup
      VMSpec.seed_pool
      vm = make_vm(host)
      Hotdish::VMs::Locks.claim(1_i64, "web01")
      expect_raises(Hotdish::VMs::BusyError, /busy/) { service.start(vm, VMSpec.actor) }
      expect_raises(Hotdish::VMs::BusyError) { service.resize(vm, 4, nil, nil, false, VMSpec.actor) }
      Hotdish::VMs::Locks.release(1_i64, "web01")
      service.start(vm, VMSpec.actor)
    end
  end

  describe "protection" do
    it "needs the typed name to turn protection off" do
      host = VMSpec.setup
      VMSpec.seed_pool
      vm = make_vm(host, protect: true)
      expect_raises(Hotdish::VMs::ValidationError) { service.set_protected(vm, false, "wrong", VMSpec.actor) }
      expect_raises(Hotdish::VMs::ValidationError) { service.set_protected(vm, false, nil, VMSpec.actor) }
      Hotdish::VMs::Repo.find!(vm.id).protected.should be_true
      service.set_protected(vm, false, "web01", VMSpec.actor)
      Hotdish::VMs::Repo.find!(vm.id).protected.should be_false
      service.set_protected(vm, true, nil, VMSpec.actor)
      Hotdish::VMs::Repo.find!(vm.id).protected.should be_true
      Hotdish.db.reader.scalar("SELECT COUNT(*) FROM audit_log WHERE action = 'vm.unprotect' AND result = 'ok'").as(Int64).should eq(1)
    end
  end

  describe "resize" do
    it "refuses to shrink a disk" do
      host = VMSpec.setup
      VMSpec.seed_pool
      vm = make_vm(host)
      error = expect_raises(Hotdish::VMs::ValidationError, /only grow/) { service.resize(vm, nil, nil, 10_i64, false, VMSpec.actor) }
      error.message.to_s.should contain("20 GB")
      host.grown.should be_empty
    end

    it "grows disk, cpu and ram and records them" do
      host = VMSpec.setup
      VMSpec.seed_pool
      vm = make_vm(host)
      service.resize(vm, 4, 4096_i64, 40_i64, false, VMSpec.actor).should be_nil
      host.resources.should eq([{"web01", 4, 4096_i64}])
      host.grown.should eq([{"web01", 40_i64}])
      fresh = Hotdish::VMs::Repo.find!(vm.id)
      {fresh.vcpus, fresh.ram_mb, fresh.disk_gb}.should eq({4, 4096_i64, 40_i64})
      host.calls.none?(&.starts_with?("power")).should be_true
    end

    it "only sends what changed" do
      host = VMSpec.setup
      VMSpec.seed_pool
      vm = make_vm(host)
      service.resize(vm, 2, 4096_i64, nil, false, VMSpec.actor)
      host.resources.should eq([{"web01", nil, 4096_i64}])
      expect_raises(Hotdish::VMs::ValidationError, /nothing to change/) { service.resize(vm, nil, 4096_i64, 20_i64, false, VMSpec.actor) }
    end

    it "checks capacity for the deltas only" do
      host = VMSpec.setup(VMSpec::StubHost.new(total_mb: 8192_i64, allocated_mb: 2048_i64))
      VMSpec.seed_pool
      vm = make_vm(host)
      service.resize(vm, nil, 4096_i64, nil, false, VMSpec.actor)
      expect_raises(Hotdish::VMs::CapacityError) { service.resize(Hotdish::VMs::Repo.find!(vm.id), nil, 12000_i64, nil, false, VMSpec.actor) }
      service.resize(Hotdish::VMs::Repo.find!(vm.id), nil, 1024_i64, nil, false, VMSpec.actor)
    end

    it "restarts gracefully through a job when asked" do
      host = VMSpec.setup
      VMSpec.seed_pool
      vm = make_vm(host)
      job_id = service.resize(vm, 4, nil, nil, true, VMSpec.actor).not_nil!
      VMSpec.wait_idle
      host.calls.select(&.starts_with?("power")).should eq(["power web01 shutdown", "power web01 start"])
      job = Hotdish::Jobs.find(job_id).not_nil!
      job.kind.should eq("vm.restart")
      job.status.should eq("succeeded")
      Hotdish::VMs::Locks.busy?(1_i64, "web01").should be_false
    end

    it "forces the VM off when it won't shut down" do
      host = VMSpec.setup
      VMSpec.seed_pool
      vm = make_vm(host)
      host.shutdown_works = false
      service.resize(vm, 4, nil, nil, true, VMSpec.actor)
      VMSpec.wait_idle
      host.calls.select(&.starts_with?("power")).should eq(["power web01 shutdown", "power web01 forceoff", "power web01 start"])
    end

    it "waits for a protected VM that shuts down slowly, then starts it again" do
      host = VMSpec.setup
      service.slow_shutdown_timeout = 10.seconds
      VMSpec.seed_pool
      vm = make_vm(host, protect: true)
      host.shutdown_works = false
      job_id = service.restart(vm, VMSpec.actor)
      sleep 250.milliseconds
      host.calls.should contain("power web01 shutdown")
      host.add_domain("web01", Hotdish::HostTypes::DomainState::ShutOff)
      VMSpec.wait_idle
      Hotdish::Jobs.find(job_id).not_nil!.status.should eq("succeeded")
      host.calls.select(&.starts_with?("power")).should eq(["power web01 shutdown", "power web01 start"])
    end

    it "won't force a protected VM off and audits the failed restart after the size was applied" do
      host = VMSpec.setup
      VMSpec.seed_pool
      vm = make_vm(host, protect: true)
      host.shutdown_works = false
      job_id = service.resize(vm, 4, nil, nil, true, VMSpec.actor).not_nil!
      VMSpec.wait_idle
      host.calls.none?(&.ends_with?("forceoff")).should be_true
      Hotdish::VMs::Repo.find!(vm.id).vcpus.should eq(4)
      job = Hotdish::Jobs.find(job_id).not_nil!
      job.status.should eq("failed")
      job.error.to_s.should contain("didn't shut down")
      Hotdish.db.reader.scalar("SELECT COUNT(*) FROM audit_log WHERE action = 'vm.resize' AND result = 'ok'").as(Int64).should eq(1)
      Hotdish.db.reader.scalar("SELECT COUNT(*) FROM audit_log WHERE action = 'vm.restart' AND result = 'failed'").as(Int64).should eq(1)
    end

    it "refuses a disk resize for an adopted VM with unknown disk size" do
      host = VMSpec.setup
      host.add_domain("legacy")
      adopted = Hotdish::VMs::Drift.adopt("legacy", 1_i64, VMSpec.actor)
      adopted.disk_gb.should eq(0)
      expect_raises(Hotdish::VMs::ValidationError, /unknown/) { service.resize(adopted, nil, nil, 40_i64, false, VMSpec.actor) }
      host.grown.should be_empty
      service.resize(adopted, 4, nil, nil, false, VMSpec.actor)
      Hotdish::VMs::Repo.find!(adopted.id).vcpus.should eq(4)
    end

    it "doesn't start a VM that was already stopped" do
      host = VMSpec.setup
      VMSpec.seed_pool
      vm = make_vm(host)
      service.stop(vm, VMSpec.actor)
      host.calls.clear
      service.resize(vm, 4, nil, nil, true, VMSpec.actor)
      host.calls.none?(&.starts_with?("power")).should be_true
    end
  end

  describe "delete" do
    it "needs the typed name" do
      host = VMSpec.setup
      VMSpec.seed_pool
      vm = make_vm(host)
      expect_raises(Hotdish::VMs::ValidationError, /type web01/) { service.delete(vm, "web02", VMSpec.actor) }
      Hotdish::VMs::Repo.find?(vm.id).should_not be_nil
      host.removed.should be_empty
    end

    it "refuses while protected" do
      host = VMSpec.setup
      VMSpec.seed_pool
      vm = make_vm(host, protect: true)
      expect_raises(Hotdish::VMs::ProtectedError) { service.delete(vm, "web01", VMSpec.actor) }
      Hotdish::VMs::Repo.find?(vm.id).should_not be_nil
    end

    it "removes the domain, releases the address and deletes the row" do
      host = VMSpec.setup
      VMSpec.seed_pool
      vm = make_vm(host)
      free_before = Hotdish::VMs::IpPool.free_count(1_i64)
      job_id = service.delete(vm, "web01", VMSpec.actor)
      VMSpec.wait_idle
      host.removed.should eq(["web01"])
      Hotdish::VMs::Repo.find?(vm.id).should be_nil
      Hotdish::VMs::IpPool.free_count(1_i64).should eq(free_before + 1)
      Hotdish::Jobs.find(job_id).not_nil!.status.should eq("succeeded")
      Hotdish.db.reader.query_one("SELECT target FROM audit_log WHERE action = 'vm.deleted' AND result = 'ok'", as: String).should eq("web01")
    end

    it "deletes the tailscale device when oauth is configured" do
      host = VMSpec.setup
      VMSpec.seed_pool
      vm = make_vm(host)
      client = SpecSupport::FakeTailscale.install
      client.devices << SpecSupport::FakeTailscale.device("dev-1", "web01", ["100.101.102.103"], true)
      client.devices << SpecSupport::FakeTailscale.device("dev-2", "other", ["100.1.1.1"], true)
      service.delete(vm, "web01", VMSpec.actor)
      VMSpec.wait_idle
      client.deleted.should eq(["dev-1"])
    end

    it "carries on when no tailscale client is configured or no device matches" do
      host = VMSpec.setup
      VMSpec.seed_pool
      vm = make_vm(host)
      SpecSupport::FakeTailscale.install
      service.delete(vm, "web01", VMSpec.actor)
      VMSpec.wait_idle
      Hotdish::VMs::Repo.find?(vm.id).should be_nil
    end

    it "leaves the status alone when the host isn't connected" do
      host = VMSpec.setup
      VMSpec.seed_pool
      vm = make_vm(host)
      Hotdish::Hosts.clear
      expect_raises(Hotdish::VMs::Error, /isn't connected/) { service.delete(vm, "web01", VMSpec.actor) }
      Hotdish::VMs::Repo.find!(vm.id).status.should eq("ready")
      expect_raises(Hotdish::VMs::Error) { service.cleanup(Hotdish::VMs::Repo.find!(vm.id), "web01", VMSpec.actor) }
      Hotdish::VMs::Repo.find!(vm.id).status.should eq("ready")
    end

    it "deletes the tailscale device by the stored id" do
      host = VMSpec.setup
      VMSpec.seed_pool
      client = SpecSupport::FakeTailscale.install
      client.devices << SpecSupport::FakeTailscale.device("dev-9", "renamed-by-tailscale", ["100.101.102.103"], true)
      vm = make_vm(host)
      Hotdish::VMs::Repo.find!(vm.id).tailscale_device_id.should eq("dev-9")
      service.delete(vm, "web01", VMSpec.actor)
      VMSpec.wait_idle
      client.deleted.should eq(["dev-9"])
    end

    it "won't delete a same-named device that has another address" do
      host = VMSpec.setup
      VMSpec.seed_pool
      vm = make_vm(host)
      client = SpecSupport::FakeTailscale.install
      client.devices << SpecSupport::FakeTailscale.device("dev-x", "web01", ["100.99.99.99"], true)
      service.delete(vm, "web01", VMSpec.actor)
      VMSpec.wait_idle
      client.deleted.should be_empty
      Hotdish::VMs::Repo.find?(vm.id).should be_nil
    end

    it "forgets the vm in known_hosts" do
      host = VMSpec.setup
      VMSpec.seed_pool
      vm = make_vm(host)
      File.write(Hotdish::Keys.known_hosts_path, "x\n")
      service.delete(vm, "web01", VMSpec.actor)
      VMSpec.wait_idle
      runner = Hotdish::Shell.runner.as(SpecSupport::FakeRunner)
      runner.ran?("ssh-keygen", "-R", "100.101.102.103", "-f", Hotdish::Keys.known_hosts_path).should be_true
      runner.ran?("ssh-keygen", "-R", "10.0.0.2", "-f", Hotdish::Keys.known_hosts_path).should be_true
    end

    it "skips known_hosts cleanup when the file is missing" do
      host = VMSpec.setup
      VMSpec.seed_pool
      vm = make_vm(host)
      service.delete(vm, "web01", VMSpec.actor)
      VMSpec.wait_idle
      Hotdish::Shell.runner.as(SpecSupport::FakeRunner).ran?("ssh-keygen", "-R").should be_false
    end

    it "marks the VM failed when removal fails" do
      host = VMSpec.setup
      VMSpec.seed_pool
      vm = make_vm(host)
      Hotdish::Hosts.register(FailingRemove.new)
      job_id = service.delete(vm, "web01", VMSpec.actor)
      VMSpec.wait_idle
      Hotdish::Jobs.find(job_id).not_nil!.status.should eq("failed")
      Hotdish::VMs::Repo.find!(vm.id).status.should eq("failed")
    end
  end

  describe "cleanup" do
    it "cleans up a failed create even when protected" do
      host = VMSpec.setup
      VMSpec.seed_pool
      host.provision_error = "boom"
      vm, _ = Hotdish::VMs::Service.create(VMSpec.params("web01", protect: true), VMSpec.actor)
      VMSpec.wait_idle
      free_before = Hotdish::VMs::IpPool.free_count(1_i64)
      service.cleanup(Hotdish::VMs::Repo.find!(vm.id), "web01", VMSpec.actor)
      VMSpec.wait_idle
      Hotdish::VMs::Repo.find?(vm.id).should be_nil
      Hotdish::VMs::IpPool.free_count(1_i64).should eq(free_before + 1)
      host.removed.should eq(["web01"])
    end

    it "needs the typed name to clean up" do
      host = VMSpec.setup
      VMSpec.seed_pool
      host.provision_error = "boom"
      vm, _ = Hotdish::VMs::Service.create(VMSpec.params("web01"), VMSpec.actor)
      VMSpec.wait_idle
      expect_raises(Hotdish::VMs::ValidationError, /type web01/) { service.cleanup(Hotdish::VMs::Repo.find!(vm.id), "nope", VMSpec.actor) }
      Hotdish::VMs::Repo.find!(vm.id).status.should eq("failed")
    end

    it "refuses to clean up a VM that didn't fail" do
      host = VMSpec.setup
      VMSpec.seed_pool
      vm = make_vm(host)
      expect_raises(Hotdish::VMs::Error, /nothing to clean up/) { service.cleanup(vm, "web01", VMSpec.actor) }
    end
  end

  describe "notes" do
    it "saves notes" do
      host = VMSpec.setup
      VMSpec.seed_pool
      vm = make_vm(host)
      service.update_notes(vm, "runs the blog", VMSpec.actor)
      Hotdish::VMs::Repo.find!(vm.id).notes.should eq("runs the blog")
    end
  end
end
