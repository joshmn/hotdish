require "./support/all"

private def managed_vm(host : VMSpec::StubHost, name : String = "web01") : Hotdish::VMs::VM
  vm, _ = Hotdish::VMs::Service.create(VMSpec.params(name), VMSpec.actor)
  VMSpec.wait_idle
  Hotdish::VMs::Repo.find!(vm.id)
end

describe Hotdish::VMs::Drift do
  it "reports nothing when everything lines up" do
    host = VMSpec.setup
    VMSpec.seed_pool
    managed_vm(host)
    report = Hotdish::VMs::Drift.report(1_i64)
    report.empty?.should be_true
  end

  it "lists unknown domains and only ignores a drill vm while its drill runs" do
    host = VMSpec.setup
    VMSpec.seed_pool
    host.add_domain("mystery")
    host.add_domain("drill-web01-20261201")
    job_id = Hotdish.db.writer.exec("INSERT INTO jobs (host_id, kind, status, actor, params) VALUES (1, 'drill', 'running', 'system', ?)", {drill_vm: "drill-web01-20261201"}.to_json).last_insert_id
    Hotdish::VMs::Drift.report(1_i64).unknown_domains.map(&.name).should eq(["mystery"])
    Hotdish.db.writer.exec("UPDATE jobs SET status = 'failed' WHERE id = ?", job_id)
    Hotdish::VMs::Drift.report(1_i64).unknown_domains.map(&.name).should eq(["mystery", "drill-web01-20261201"])
  end

  it "lists orphan addresses" do
    host = VMSpec.setup
    VMSpec.seed_pool
    vm = managed_vm(host)
    Hotdish.db.writer.exec("UPDATE ips SET state = 'used' WHERE address = '10.0.0.7'")
    Hotdish.db.writer.exec("UPDATE ips SET state = 'reserved', vm_id = NULL WHERE address = '10.0.0.8'")
    report = Hotdish::VMs::Drift.report(1_i64)
    report.orphan_ips.map(&.address).should eq(["10.0.0.7", "10.0.0.8"])
    report.orphan_ips.map(&.state).should eq(["used", "reserved"])
  end

  it "lists ip mismatches from the guest" do
    host = VMSpec.setup
    VMSpec.seed_pool
    vm = managed_vm(host)
    host.interfaces["web01"] = [
      Hotdish::HostTypes::GuestInterface.new("lo", nil, ["127.0.0.1"]),
      Hotdish::HostTypes::GuestInterface.new("eth0", nil, ["10.0.0.50/28", "fe80::1/64"]),
      Hotdish::HostTypes::GuestInterface.new("tailscale0", nil, ["100.1.1.1/32"]),
    ]
    report = Hotdish::VMs::Drift.report(1_i64)
    report.ip_mismatches.size.should eq(1)
    report.ip_mismatches.first.vm_name.should eq("web01")
    report.ip_mismatches.first.expected.should eq(vm.ip_address)
    report.ip_mismatches.first.actual.should eq(["10.0.0.50"])
  end

  it "skips mismatch checks for stopped VMs and dead agents" do
    host = VMSpec.setup
    VMSpec.seed_pool
    managed_vm(host)
    host.agent_alive = false
    Hotdish::VMs::Drift.report(1_i64).ip_mismatches.should be_empty
  end

  it "lists missing domains" do
    host = VMSpec.setup
    VMSpec.seed_pool
    managed_vm(host)
    host.domains.delete("web01")
    Hotdish::VMs::Drift.report(1_i64).missing_domains.should eq(["web01"])
  end

  it "adopts a domain without an address, protected and ready" do
    host = VMSpec.setup
    host.add_domain("legacy", Hotdish::HostTypes::DomainState::Running, "uuid-legacy", ["52:54:00:11:22:33"])
    vm = Hotdish::VMs::Drift.adopt("legacy", 1_i64, VMSpec.actor)
    vm.name.should eq("legacy")
    vm.status.should eq("ready")
    vm.protected.should be_true
    vm.ip_address.should be_nil
    vm.uuid.should eq("uuid-legacy")
    vm.mac.should eq("52:54:00:11:22:33")
    vm.vcpus.should eq(2)
    vm.ram_mb.should eq(2048)
    vm.desired_state.should eq("running")
    Hotdish.db.reader.scalar("SELECT COUNT(*) FROM backup_schedules WHERE vm_id = ?", vm.id).as(Int64).should eq(1)
    Hotdish::VMs::Drift.report(1_i64).unknown_domains.should be_empty
    expect_raises(Hotdish::VMs::ValidationError, /already manages a VM named legacy/) { Hotdish::VMs::Drift.adopt("legacy", 1_i64, VMSpec.actor) }
  end

  it "won't add an address to an adopted VM, since the ones it has aren't on record" do
    host = VMSpec.setup
    VMSpec.seed_pool
    host.add_domain("legacy", Hotdish::HostTypes::DomainState::Running, "uuid-legacy", ["52:54:00:11:22:33"])
    vm = Hotdish::VMs::Drift.adopt("legacy", 1_i64, VMSpec.actor)
    expect_raises(Hotdish::VMs::ValidationError, /which addresses legacy already uses/) { Hotdish::VMs::Service.add_ip(vm, nil, VMSpec.actor) }
    host.written.should be_empty
    host.filters.should be_empty
    Hotdish::VMs::IpPool.addresses_for(vm.id).should be_empty
  end

  it "refuses to adopt a domain whose MAC belongs to another VM" do
    host = VMSpec.setup
    VMSpec.seed_pool
    managed = managed_vm(host)
    host.add_domain("clone", Hotdish::HostTypes::DomainState::Running, "uuid-clone", [managed.mac])
    expect_raises(Hotdish::VMs::ValidationError, /MAC/) { Hotdish::VMs::Drift.adopt("clone", 1_i64, VMSpec.actor) }
    Hotdish::VMs::Repo.find_by_name?("clone").should be_nil
    Hotdish.db.reader.scalar("SELECT COUNT(*) FROM audit_log WHERE action = 'drift.adopt' AND result = 'failed'").as(Int64).should eq(1)
  end

  it "stores the image username on an adopted VM" do
    host = VMSpec.setup
    host.add_domain("legacy")
    Hotdish::VMs::Drift.adopt("legacy", 1_i64, VMSpec.actor).username.should eq("ubuntu")
  end

  it "refuses to adopt names Hotdish can't manage" do
    host = VMSpec.setup
    host.add_domain("Legacy_Box")
    expect_raises(Hotdish::VMs::ValidationError, /Rename the domain/) { Hotdish::VMs::Drift.adopt("Legacy_Box", 1_i64, VMSpec.actor) }
    Hotdish::VMs::Repo.find_by_name?("Legacy_Box").should be_nil
  end

  it "stores the last report from a check and from a refresh job" do
    host = VMSpec.setup
    VMSpec.seed_pool
    Hotdish::VMs::Drift.clear_reports
    Hotdish::VMs::Drift.last_report(1_i64).should be_nil
    host.add_domain("mystery")
    Hotdish::VMs::Drift.check(host)
    report, stamp = Hotdish::VMs::Drift.last_report(1_i64).not_nil!
    report.unknown_domains.map(&.name).should eq(["mystery"])
    (Time.utc.to_unix - stamp).should be < 5
    host.domains.delete("mystery")
    job_id = Hotdish::VMs::Drift.refresh(1_i64, VMSpec.actor)
    VMSpec.wait_idle
    Hotdish::Jobs.find(job_id).not_nil!.kind.should eq("drift.refresh")
    Hotdish::Jobs.find(job_id).not_nil!.status.should eq("succeeded")
    Hotdish::VMs::Drift.last_report(1_i64).not_nil![0].empty?.should be_true
    expect_raises(Hotdish::VMs::ValidationError) { Hotdish::VMs::Drift.refresh(9_i64, VMSpec.actor) }
  end

  it "adopts a stopped domain as stopped" do
    host = VMSpec.setup
    host.add_domain("legacy", Hotdish::HostTypes::DomainState::ShutOff)
    Hotdish::VMs::Drift.adopt("legacy", 1_i64, VMSpec.actor).desired_state.should eq("stopped")
  end

  it "fails to adopt a domain that doesn't exist" do
    VMSpec.setup
    expect_raises(Hotdish::VMs::Error, /couldn't read/) { Hotdish::VMs::Drift.adopt("ghost", 1_i64, VMSpec.actor) }
  end

  it "fires and resolves the host_drift alert" do
    host = VMSpec.setup
    VMSpec.seed_pool
    host.add_domain("mystery")
    Hotdish::VMs::Drift.check(host)
    alert = Hotdish::Monitoring::Alerts.firing_for("host_drift").first
    alert.message.should contain("1 unknown domain")
    alert.host_id.should eq(1)
    host.domains.delete("mystery")
    Hotdish::VMs::Drift.check(host)
    Hotdish::Monitoring::Alerts.firing_for("host_drift").should be_empty
    Hotdish::Monitoring::Alerts.find(alert.id).not_nil!.status.should eq("resolved")
  end
end
