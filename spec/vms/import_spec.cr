require "./support/all"

private def outside_vm(host : VMSpec::StubHost, name : String, mac : String = "52:54:00:aa:00:01", address : String = "203.0.113.24/24",
                       state : Hotdish::HostTypes::DomainState = Hotdish::HostTypes::DomainState::Running, agent : Bool = true, bridge : String? = "br0",
                       os_id : String = "ubuntu", os_version : String = "24.04", snapshots : Array(String) = [] of String) : Nil
  host.add_domain(name, state, "uuid-#{name}", [mac])
  info = host.domain(name).not_nil!
  disks = [
    Hotdish::HostTypes::ImportDisk.new("vda", "/var/lib/libvirt/images/#{name}.qcow2", false, 20_i64 * 1024 * 1024 * 1024, nil, true),
    Hotdish::HostTypes::ImportDisk.new("vdb", "/dev/vg0/#{name}-data", true, 50_i64 * 1024 * 1024 * 1024, "data"),
  ]
  nics = [Hotdish::HostTypes::ImportNic.new(mac, bridge, bridge ? nil : "default")]
  interfaces = [Hotdish::HostTypes::GuestInterface.new("eth0", mac, [address])]
  look = Hotdish::HostTypes::ImportLook.new(info, disks, nics, agent, os_id, os_version, "#{os_id} #{os_version}", ["deploy"], agent ? interfaces : [] of Hotdish::HostTypes::GuestInterface, "203.0.113.1", snapshots)
  host.import_looks[name] = look
  host.interfaces[name] = [Hotdish::HostTypes::GuestInterface.new("eth0", mac, [address.partition('/')[0]])]
end

private def candidate(survey : Hotdish::VMs::Import::Survey, name : String) : Hotdish::VMs::Import::Candidate
  survey.candidates.find { |found| found.name == name }.not_nil!
end

describe Hotdish::VMs::Import do
  it "says which VMs are ready and why the others aren't" do
    host = VMSpec.setup
    outside_vm(host, "web-01")
    outside_vm(host, "stopped", "52:54:00:aa:00:02", "203.0.113.26/24", Hotdish::HostTypes::DomainState::ShutOff, agent: false)
    outside_vm(host, "noagent", "52:54:00:aa:00:03", "203.0.113.27/24", agent: false)
    outside_vm(host, "natted", "52:54:00:aa:00:04", "192.168.122.4/24", bridge: nil)
    outside_vm(host, "windows", "52:54:00:aa:00:05", "203.0.113.30/24", os_id: "mswindows", os_version: "10")
    outside_vm(host, "snappy", "52:54:00:aa:00:06", "203.0.113.31/24", snapshots: ["pre-upgrade"])
    outside_vm(host, "Bad_Name", "52:54:00:aa:00:07", "203.0.113.32/24")
    survey = Hotdish::VMs::Import.survey(1_i64)
    candidate(survey, "web-01").ready?.should be_true
    candidate(survey, "web-01").addresses.should eq(["203.0.113.24/24"])
    candidate(survey, "stopped").blockers.first.should contain("it's off")
    candidate(survey, "noagent").blockers.first.should contain("qemu-guest-agent")
    candidate(survey, "natted").blockers.first.should contain("isn't on br0")
    candidate(survey, "windows").blockers.first.should contain("can't manage")
    candidate(survey, "snappy").blockers.first.should contain("snapshots")
    candidate(survey, "Bad_Name").blockers.first.should contain("rename it")
  end

  it "proposes a pool from the addresses the VMs use and keeps the left out ones off limits" do
    host = VMSpec.setup
    outside_vm(host, "web-01")
    outside_vm(host, "windows", "52:54:00:aa:00:05", "203.0.113.30/24", os_id: "mswindows", os_version: "10")
    outside_vm(host, "single", "52:54:00:aa:00:08", "198.51.100.7/32")
    survey = Hotdish::VMs::Import.survey(1_i64)
    survey.pools.size.should eq(2)
    block = survey.pools.find(&.cidr).not_nil!
    block.cidr.should eq("203.0.113.0/24")
    block.gateway.should eq("203.0.113.1")
    block.excluded.should eq(["203.0.113.30"])
    survey.pools.find { |pool| pool.cidr.nil? }.not_nil!.addresses.should eq(["198.51.100.7"])
  end

  it "flags an address another VM already holds" do
    host = VMSpec.setup
    VMSpec.seed_pool(cidr: "203.0.113.0/28", gateway: "203.0.113.1")
    vm, _ = Hotdish::VMs::Service.create(VMSpec.params("db-02"), VMSpec.actor)
    VMSpec.wait_idle
    taken = Hotdish::VMs::Repo.find!(vm.id).ip_address.not_nil!
    outside_vm(host, "web-01", address: "#{taken}/28")
    candidate(Hotdish::VMs::Import.survey(1_i64), "web-01").blockers.should contain("#{taken} is already db-02's address")
  end

  it "brings a VM in with its own addresses and disks" do
    host = VMSpec.setup
    VMSpec.install_hotdish_key
    outside_vm(host, "web-01")
    job_id = Hotdish::VMs::Service.bring_in(1_i64, [Hotdish::VMs::Service::ImportPick.new("web-01", "deploy")], VMSpec.actor)
    VMSpec.wait_idle
    Hotdish::Jobs.find(job_id).not_nil!.status.should eq("succeeded")
    vm = Hotdish::VMs::Repo.find_by_name?("web-01").not_nil!
    vm.status.should eq("ready")
    vm.ip_address.should eq("203.0.113.24")
    vm.uuid.should eq("uuid-web-01")
    vm.disk_gb.should eq(20)
    vm.username.should eq("deploy")
    Hotdish.db.reader.query_one("SELECT origin FROM vms WHERE id = ?", vm.id, as: String).should eq("imported")
    Hotdish::VMs::Disks.list(vm.id).map(&.name).should eq(["data"])
    spec = host.imported.first
    spec.disks.map(&.target).should eq(["vda", "vdb"])
    spec.disks.first.path.should eq(Hotdish::Paths.disk("web-01"))
    spec.disks.last.path.should eq(Hotdish::Paths.data_disk("web-01", "data"))
    host.filters.should be_empty
    Hotdish::VMs::GuestNetwork.managed?(vm.id).should be_false
    Hotdish::VMs::Limits.for(vm.id).none?.should be_true
    spec.disks.map(&.source).should eq(["/var/lib/libvirt/images/web-01.qcow2", nil])
    spec.copy_mib.should eq(50)
    host.execs.any? { |argv| argv.includes?("deploy") }.should be_true
    host.execs.none? { |argv| argv.any?(&.includes?("hotdish-backup")) }.should be_true
    host.execs.should_not contain(["netplan", "apply"])
    Hotdish::VMs::IpPool.subnets(1_i64).map(&.cidr).should eq(["203.0.113.0/24"])
  end

  it "keeps the setup it came with until the restart, then clears it when the VM comes back" do
    host = VMSpec.setup
    outside_vm(host, "web-01")
    Hotdish::VMs::Service.bring_in(1_i64, [Hotdish::VMs::Service::ImportPick.new("web-01", "deploy")], VMSpec.actor)
    VMSpec.wait_idle
    vm = Hotdish::VMs::Repo.find_by_name?("web-01").not_nil!
    host.calls.should_not contain("power web-01 shutdown")
    Hotdish::VMs::Service.import_fallback(vm.id).not_nil!.should contain("uuid-web-01")
    Hotdish::VMs::Restarts.find?(vm.id).should be_nil
    setup = Hotdish::HostTypes::VmSetup.new(vcpus: 2, ram_mb: 2048_i64, cpu_mode: "host-model")
    Hotdish::VMs::Pending.record(vm, Hotdish::HostTypes::VmConfig.new(saved: setup, running: setup, autostart: true, kvm: true)).changes.map(&.key).should eq(["import"])
    job_id = Hotdish::VMs::Service.restart(vm, VMSpec.actor)
    VMSpec.wait_idle
    Hotdish::Jobs.find(job_id).not_nil!.status.should eq("succeeded")
    host.calls.should contain("power web-01 shutdown")
    host.calls.should contain("power web-01 start")
    Hotdish::VMs::Service.import_fallback(vm.id).should be_nil
    host.reverted.should be_empty
  end

  it "puts the old setup back when the VM doesn't come back after the restart" do
    host = VMSpec.setup
    Hotdish::VMs::Service.import_agent_wait = 0.seconds
    outside_vm(host, "web-01")
    Hotdish::VMs::Service.bring_in(1_i64, [Hotdish::VMs::Service::ImportPick.new("web-01", "deploy")], VMSpec.actor)
    VMSpec.wait_idle
    vm = Hotdish::VMs::Repo.find_by_name?("web-01").not_nil!
    host.agent_alive = false
    job_id = Hotdish::VMs::Service.restart(vm, VMSpec.actor)
    VMSpec.wait_idle
    job = Hotdish::Jobs.find(job_id).not_nil!
    job.status.should eq("failed")
    job.error.not_nil!.should contain("running the setup it came with again")
    host.reverted.map(&.[0]).should eq(["web-01"])
    host.filters.should be_empty
    Hotdish::VMs::Service.import_fallback(vm.id).should be_nil
    Hotdish::VMs::Repo.find!(vm.id).status.should eq("ready")
  ensure
    Hotdish::VMs::Service.import_agent_wait = 3.minutes
  end

  it "schedules the restart when asked and refuses a time in the past" do
    host = VMSpec.setup
    outside_vm(host, "web-01")
    at = Time.utc + 2.days
    Hotdish::VMs::Service.bring_in(1_i64, [Hotdish::VMs::Service::ImportPick.new("web-01", "deploy")], VMSpec.actor, at)
    VMSpec.wait_idle
    vm = Hotdish::VMs::Repo.find_by_name?("web-01").not_nil!
    Hotdish::VMs::Restarts.find?(vm.id).not_nil!.run_at.should eq(at.to_unix)
    outside_vm(host, "web-02", "52:54:00:aa:00:09", "203.0.113.25/24")
    expect_raises(Hotdish::VMs::ValidationError, /in the future/) do
      Hotdish::VMs::Service.bring_in(1_i64, [Hotdish::VMs::Service::ImportPick.new("web-02", "deploy")], VMSpec.actor, Time.utc - 1.minute)
    end
  end

  it "leaves the VM out of Hot Dish when the host can't bring it in" do
    host = VMSpec.setup
    outside_vm(host, "web-01")
    host.import_error = "blockcopy failed"
    job_id = Hotdish::VMs::Service.bring_in(1_i64, [Hotdish::VMs::Service::ImportPick.new("web-01", "deploy")], VMSpec.actor)
    VMSpec.wait_idle
    Hotdish::Jobs.find(job_id).not_nil!.status.should eq("failed")
    Hotdish::VMs::Repo.find_by_name?("web-01").should be_nil
    Hotdish::VMs::IpPool.find_address?(1_i64, "203.0.113.24").not_nil!.state.should eq("free")
  end

  it "refuses a VM that isn't ready" do
    host = VMSpec.setup
    outside_vm(host, "noagent", agent: false)
    expect_raises(Hotdish::VMs::ValidationError, /qemu-guest-agent/) do
      Hotdish::VMs::Service.bring_in(1_i64, [Hotdish::VMs::Service::ImportPick.new("noagent", "deploy")], VMSpec.actor)
    end
  end

  it "leaves ignored VMs out of drift until they're let back in" do
    host = VMSpec.setup
    outside_vm(host, "windows", os_id: "mswindows", os_version: "10")
    Hotdish::VMs::Import.ignore(1_i64, "windows", VMSpec.actor)
    Hotdish::VMs::Drift.report(1_i64).unknown_domains.should be_empty
    Hotdish::VMs::Import.survey(1_i64).candidates.should be_empty
    Hotdish::VMs::Import.ignored(1_i64).map(&.name).should eq(["windows"])
    Hotdish::VMs::Import.unignore(1_i64, "uuid-windows", VMSpec.actor)
    Hotdish::VMs::Drift.report(1_i64).unknown_domains.map(&.name).should eq(["windows"])
  end
end

private def brought_in(host : VMSpec::StubHost) : Hotdish::VMs::VM
  outside_vm(host, "web-01")
  Hotdish::VMs::Service.bring_in(1_i64, [Hotdish::VMs::Service::ImportPick.new("web-01", "deploy")], VMSpec.actor)
  VMSpec.wait_idle
  Hotdish::VMs::Repo.find_by_name?("web-01").not_nil!
end

describe "Hotdish::VMs::Service.take_network" do
  it "writes the network settings, then locks the traffic" do
    host = VMSpec.setup
    vm = brought_in(host)
    job_id = Hotdish::VMs::Service.take_network(vm, VMSpec.actor)
    VMSpec.wait_idle
    Hotdish::Jobs.find(job_id).not_nil!.status.should eq("succeeded")
    host.execs.any? { |argv| argv.any?(&.includes?("hotdish-backup")) }.should be_true
    host.filters.last.should eq({"web-01", vm.mac, ["203.0.113.24"]})
    Hotdish::VMs::GuestNetwork.managed?(vm.id).should be_true
    expect_raises(Hotdish::VMs::ValidationError, /already runs/) { Hotdish::VMs::Service.take_network(vm, VMSpec.actor) }
  end

  it "puts the old settings back when the gateway stops answering" do
    host = VMSpec.setup
    vm = brought_in(host)
    host.exec_handler = ->(argv : Array(String)) do
      failed = argv.first == "ping" && host.execs.includes?(["netplan", "apply"])
      Hotdish::HostTypes::ExecResult.new(failed ? 1 : 0, "", "")
    end
    job_id = Hotdish::VMs::Service.take_network(vm, VMSpec.actor)
    VMSpec.wait_idle
    job = Hotdish::Jobs.find(job_id).not_nil!
    job.status.should eq("failed")
    job.error.not_nil!.should contain("couldn't reach its gateway")
    job.error.not_nil!.should contain("old ones are back")
    host.execs.count(["netplan", "apply"]).should eq(2)
    host.filters.should be_empty
    Hotdish::VMs::GuestNetwork.managed?(vm.id).should be_false
  end

  it "refuses a VM with addresses it would cut off" do
    host = VMSpec.setup
    vm = brought_in(host)
    host.interfaces["web-01"] = [Hotdish::HostTypes::GuestInterface.new("eth0", vm.mac, ["203.0.113.24", "2001:db8::24", "fe80::1"])]
    expect_raises(Hotdish::VMs::ValidationError, /2001:db8::24/) { Hotdish::VMs::Service.take_network(vm, VMSpec.actor) }
    host.add_domain("web-01", uuid: vm.uuid.not_nil!, macs: [vm.mac, "52:54:00:aa:00:99"])
    expect_raises(Hotdish::VMs::ValidationError, /2 network cards/) { Hotdish::VMs::Service.take_network(vm, VMSpec.actor) }
  end

  it "keeps address, DNS and firewall changes off until then" do
    host = VMSpec.setup
    vm = brought_in(host)
    expect_raises(Hotdish::VMs::ValidationError, /Take over/) { Hotdish::VMs::Service.set_dns(vm, ["1.1.1.1"], VMSpec.actor) }
    expect_raises(Hotdish::VMs::ValidationError, /Take over/) { Hotdish::VMs::Service.add_ip(vm, nil, VMSpec.actor) }
  end
end

describe "Hotdish::VMs::Drift.due?" do
  it "checks a new host right away and then every few minutes" do
    VMSpec.setup
    Hotdish::VMs::Drift.clear_reports
    Hotdish::VMs::Drift.due?(1_i64).should be_true
    Hotdish::VMs::Drift.store_report(1_i64, Hotdish::VMs::Drift.report(1_i64))
    Hotdish::VMs::Drift.due?(1_i64).should be_false
    Hotdish::VMs::Drift.due?(1_i64, Time.utc.to_unix + 301).should be_true
  end
end
