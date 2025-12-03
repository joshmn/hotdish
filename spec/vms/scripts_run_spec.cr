require "./support/all"

private def script(name : String, body : String = "echo #{name}") : Hotdish::VMs::Script
  Hotdish::VMs::Scripts.create(name, body, VMSpec.actor)
end

private def ready_vm(host : VMSpec::StubHost, name : String = "web01") : Hotdish::VMs::VM
  vm, _ = Hotdish::VMs::Service.create(VMSpec.params(name, protect: false), VMSpec.actor)
  VMSpec.wait_idle
  host.calls.clear
  host.execs.clear
  host.written.clear
  Hotdish::VMs::Repo.find!(vm.id)
end

private def script_runs(host : VMSpec::StubHost) : Array(Array(String))
  host.execs.select { |argv| argv.first? == "timeout" }
end

describe "vm scripts" do
  it "orders scripts by name, ignoring case, with the baseline first" do
    script("b-two")
    script("A-one")
    script("20-late")
    script("10-early")
    Hotdish::VMs::Scripts.all.map(&.name).should eq(["Guest baseline", "10-early", "20-late", "A-one", "b-two"])
  end

  it "keeps the list order no matter what order the ids come in" do
    late = script("20-late")
    early = script("10-early")
    Hotdish::VMs::Scripts.ordered([late.id, early.id, late.id]).map(&.name).should eq(["10-early", "20-late"])
    expect_raises(Hotdish::VMs::ValidationError, /doesn't exist/) { Hotdish::VMs::Scripts.ordered([early.id, 9999_i64]) }
  end

  it "creates a vm with several scripts after the baseline and remembers them in order" do
    host = VMSpec.setup
    VMSpec.seed_pool
    late = script("20-late")
    early = script("10-early")
    vm, _ = Hotdish::VMs::Service.create(VMSpec.params("web01", script_ids: [late.id, early.id]), VMSpec.actor)
    VMSpec.wait_idle
    host.provisioned.first.startup_scripts.map(&.name).should eq(["Guest baseline", "10-early", "20-late"])
    Hotdish::VMs::Scripts.for_vm(vm.id).map(&.name).should eq(["10-early", "20-late"])
    Hotdish::VMs::Repo.find!(vm.id).script_id.should eq(early.id)
    Hotdish.db.reader.query_all("SELECT position FROM vm_scripts WHERE vm_id = ? ORDER BY position", vm.id, as: Int64).should eq([0_i64, 1_i64])
  end

  it "still takes a single script id" do
    host = VMSpec.setup
    VMSpec.seed_pool
    rails = script("rails")
    vm, _ = Hotdish::VMs::Service.create(VMSpec.params("web01", script_id: rails.id), VMSpec.actor)
    VMSpec.wait_idle
    host.provisioned.first.startup_scripts.map(&.name).should eq(["Guest baseline", "rails"])
    Hotdish::VMs::Scripts.for_vm(vm.id).map(&.id).should eq([rails.id])
  end

  it "does not run the baseline twice when it is also picked" do
    host = VMSpec.setup
    VMSpec.seed_pool
    baseline = Hotdish::VMs::Scripts.baseline
    rails = script("rails")
    Hotdish::VMs::Service.create(VMSpec.params("web01", script_ids: [baseline.id, rails.id]), VMSpec.actor)
    VMSpec.wait_idle
    host.provisioned.first.startup_scripts.map(&.name).should eq(["Guest baseline", "rails"])
  end

  it "refuses an unknown script without creating anything" do
    VMSpec.setup
    VMSpec.seed_pool
    expect_raises(Hotdish::VMs::ValidationError) do
      Hotdish::VMs::Service.create(VMSpec.params("web01", script_ids: [9999_i64]), VMSpec.actor)
    end
    Hotdish::VMs::Repo.find_by_name?("web01").should be_nil
    Hotdish.db.reader.scalar("SELECT COUNT(*) FROM vm_scripts").as(Int64).should eq(0)
  end

  it "drops a deleted script from the vms that used it and keeps the rest" do
    VMSpec.setup
    VMSpec.seed_pool
    early = script("10-early")
    late = script("20-late")
    vm, _ = Hotdish::VMs::Service.create(VMSpec.params("web01", script_ids: [early.id, late.id]), VMSpec.actor)
    VMSpec.wait_idle
    Hotdish::VMs::Scripts.delete(early.id, VMSpec.actor)
    Hotdish::VMs::Scripts.for_vm(vm.id).map(&.name).should eq(["20-late"])
    Hotdish::VMs::Repo.find!(vm.id).script_id.should be_nil
  end

  it "backfills vm_scripts from vms.script_id" do
    db = Hotdish::Database.new(File.join(SpecSupport.tmpdir, "backfill.db"))
    db.migrate!(Hotdish::CONTROLLER_MIGRATIONS.select { |migration| migration.version < 65 })
    Hotdish.db = db
    rails = script("rails")
    db.writer.exec("INSERT INTO vms (host_id, name, mac, image_id, script_id, vcpus, ram_mb, disk_gb) VALUES (1, 'old', '52:54:00:00:00:01', 1, ?, 1, 1024, 10)", rails.id)
    db.writer.exec("INSERT INTO vms (host_id, name, mac, image_id, vcpus, ram_mb, disk_gb) VALUES (1, 'bare', '52:54:00:00:00:02', 1, 1, 1024, 10)")
    db.migrate!(Hotdish::CONTROLLER_MIGRATIONS)
    old = Hotdish::VMs::Repo.find_by_name!("old")
    Hotdish::VMs::Scripts.for_vm(old.id).map(&.name).should eq(["rails"])
    Hotdish::VMs::Scripts.for_vm(Hotdish::VMs::Repo.find_by_name!("bare").id).should be_empty
    db.writer.exec("DELETE FROM vms WHERE id = ?", old.id)
    db.reader.scalar("SELECT COUNT(*) FROM vm_scripts").as(Int64).should eq(0)
  end
end

describe "running saved scripts on a vm" do
  it "writes, runs and removes each script in order and logs the output" do
    host = VMSpec.setup
    VMSpec.seed_pool
    vm = ready_vm(host)
    late = script("20-late", "echo late")
    early = script("10-early", "echo early")
    host.exec_handler = ->(argv : Array(String)) do
      if argv.first? == "timeout"
        body = host.written[argv.last][0]
        Hotdish::HostTypes::ExecResult.new(0, "ran #{body.split(' ').last}\nsecond line\n", "a warning\n")
      else
        Hotdish::HostTypes::ExecResult.new(0, "", "")
      end
    end

    job_id = Hotdish::VMs::Service.run_scripts(vm, [late.id, early.id], VMSpec.actor)
    VMSpec.wait_idle

    job = Hotdish::Jobs.find(job_id).not_nil!
    job.status.should eq("succeeded")
    job.kind.should eq("vm.run_scripts")
    lines = job.log.lines.map(&.split(' ', 2).last)
    lines.should eq([
      "running script 1 of 2 (10-early)", "ran early", "second line", "a warning", "10-early finished",
      "running script 2 of 2 (20-late)", "ran late", "second line", "a warning", "20-late finished",
      "all 2 scripts finished on web01",
    ])
    script_runs(host).should eq([
      ["timeout", "--kill-after=10", "570", "/bin/bash", "/root/hotdish-run-1.sh"],
      ["timeout", "--kill-after=10", "570", "/bin/bash", "/root/hotdish-run-2.sh"],
    ])
    host.written["/root/hotdish-run-1.sh"].should eq({"echo early", 0o700})
    host.written["/root/hotdish-run-2.sh"].should eq({"echo late", 0o700})
    host.execs.should contain(["rm", "-f", "/root/hotdish-run-1.sh"])
    host.execs.should contain(["rm", "-f", "/root/hotdish-run-2.sh"])
    Hotdish.db.reader.scalar("SELECT COUNT(*) FROM audit_log WHERE action = 'vm.run_scripts' AND result = 'ok'").as(Int64).should eq(1)
    Hotdish.db.reader.scalar("SELECT COUNT(*) FROM audit_log WHERE action = 'vm.ran_scripts' AND result = 'ok'").as(Int64).should eq(1)
  end

  it "can run the guest baseline" do
    host = VMSpec.setup
    VMSpec.seed_pool
    vm = ready_vm(host)
    job_id = Hotdish::VMs::Service.run_scripts(vm, [Hotdish::VMs::Scripts.baseline.id], VMSpec.actor)
    VMSpec.wait_idle
    Hotdish::Jobs.find(job_id).not_nil!.status.should eq("succeeded")
    host.written["/root/hotdish-run-1.sh"][0].should contain("ufw")
  end

  it "stops at the first failure and says which script failed" do
    host = VMSpec.setup
    VMSpec.seed_pool
    vm = ready_vm(host)
    first = script("10-first")
    second = script("20-second")
    host.exec_handler = ->(argv : Array(String)) do
      argv.first? == "timeout" ? Hotdish::HostTypes::ExecResult.new(3, "", "boom\n") : Hotdish::HostTypes::ExecResult.new(0, "", "")
    end

    job_id = Hotdish::VMs::Service.run_scripts(vm, [first.id, second.id], VMSpec.actor)
    VMSpec.wait_idle

    job = Hotdish::Jobs.find(job_id).not_nil!
    job.status.should eq("failed")
    job.error.should eq("10-first failed with exit code 3")
    job.log.should contain("boom")
    script_runs(host).size.should eq(1)
    host.execs.should contain(["rm", "-f", "/root/hotdish-run-1.sh"])
    Hotdish.db.reader.scalar("SELECT COUNT(*) FROM audit_log WHERE action = 'vm.ran_scripts' AND result = 'failed'").as(Int64).should eq(1)
  end

  it "says when a script ran out of time" do
    host = VMSpec.setup
    VMSpec.seed_pool
    vm = ready_vm(host)
    slow = script("slow")
    host.exec_handler = ->(argv : Array(String)) do
      argv.first? == "timeout" ? Hotdish::HostTypes::ExecResult.new(124, "", "") : Hotdish::HostTypes::ExecResult.new(0, "", "")
    end
    job_id = Hotdish::VMs::Service.run_scripts(vm, [slow.id], VMSpec.actor)
    VMSpec.wait_idle
    Hotdish::Jobs.find(job_id).not_nil!.error.not_nil!.should contain("slow took longer than")
  end

  it "refuses when the vm isn't running" do
    host = VMSpec.setup
    VMSpec.seed_pool
    vm = ready_vm(host)
    rails = script("rails")
    host.add_domain(vm.name, Hotdish::HostTypes::DomainState::ShutOff)
    expect_raises(Hotdish::VMs::Error, /isn't running/) { Hotdish::VMs::Service.run_scripts(vm, [rails.id], VMSpec.actor) }
    host.written.should be_empty
    Hotdish.db.reader.scalar("SELECT COUNT(*) FROM audit_log WHERE action = 'vm.run_scripts' AND result = 'failed'").as(Int64).should eq(1)
  end

  it "needs at least one known script" do
    host = VMSpec.setup
    VMSpec.seed_pool
    vm = ready_vm(host)
    expect_raises(Hotdish::VMs::ValidationError, /pick at least one/) { Hotdish::VMs::Service.run_scripts(vm, [] of Int64, VMSpec.actor) }
    expect_raises(Hotdish::VMs::ValidationError, /doesn't exist/) { Hotdish::VMs::Service.run_scripts(vm, [9999_i64], VMSpec.actor) }
  end
end
