require "./support/all"
require "../../src/hotdish/firewalls"

private def input(protocol : String, ports : String = "", source : String = "any", note : String = "") : Hotdish::Firewalls::RuleInput
  Hotdish::Firewalls::RuleInput.new(protocol, ports, source, note)
end

private def starter(name : String) : Hotdish::Firewalls::Firewall
  Hotdish::Firewalls::Repo.find_by_name?(name).not_nil!
end

private def created_vm(host : VMSpec::StubHost, name : String = "web01", firewall_ids : Array(Int64) = [] of Int64) : Hotdish::VMs::VM
  vm, _ = Hotdish::VMs::Service.create(VMSpec.params(name, firewall_ids: firewall_ids), VMSpec.actor)
  VMSpec.wait_idle
  Hotdish::VMs::Repo.find!(vm.id)
end

private def last_job(kind : String) : Hotdish::Jobs::Job
  Hotdish::Jobs.recent(50).find { |job| job.kind == kind }.not_nil!
end

describe Hotdish::Firewalls::Rules do
  it "parses ports, ranges and sources" do
    rule = Hotdish::Firewalls::Rules.parse(input("TCP", "8000-8100", "203.0.113.9/24", " api "))
    rule.protocol.should eq("tcp")
    rule.port_from.should eq(8000)
    rule.port_to.should eq(8100)
    rule.source.should eq("203.0.113.0/24")
    rule.note.should eq("api")
    rule.summary.should eq("TCP 8000-8100 from 203.0.113.0/24")
    Hotdish::Firewalls::Rules.parse(input("udp", "53-53")).port_to.should be_nil
    Hotdish::Firewalls::Rules.parse(input("tcp", "")).ports_label.should eq("All ports")
    Hotdish::Firewalls::Rules.parse(input("tcp", "22", "198.51.100.7")).source.should eq("198.51.100.7/32")
    Hotdish::Firewalls::Rules.parse(input("tcp", "22", "0.0.0.0/0")).source.should eq("any")
    Hotdish::Firewalls::Rules.parse(input("any", "", "tailnet")).summary.should eq("Any from your tailnet")
  end

  it "maps my tailnet to the CGNAT range for the host" do
    Hotdish::Firewalls::Rules.parse(input("any", "", "tailnet")).to_host.source.should eq("100.64.0.0/10")
  end

  it "rejects what it can't use with plain messages" do
    expect_raises(Hotdish::Firewalls::ValidationError, /TCP, UDP, ICMP or any/) { Hotdish::Firewalls::Rules.parse(input("sctp")) }
    expect_raises(Hotdish::Firewalls::ValidationError, /isn't a port/) { Hotdish::Firewalls::Rules.parse(input("tcp", "http")) }
    expect_raises(Hotdish::Firewalls::ValidationError, /isn't a port/) { Hotdish::Firewalls::Rules.parse(input("tcp", "70000")) }
    expect_raises(Hotdish::Firewalls::ValidationError, /backwards/) { Hotdish::Firewalls::Rules.parse(input("tcp", "90-80")) }
    expect_raises(Hotdish::Firewalls::ValidationError, /can't have a port/) { Hotdish::Firewalls::Rules.parse(input("icmp", "8")) }
    expect_raises(Hotdish::Firewalls::ValidationError, /isn't an address/) { Hotdish::Firewalls::Rules.parse(input("tcp", "22", "10.0.0.0/40")) }
    expect_raises(Hotdish::Firewalls::ValidationError, /type the addresses/) { Hotdish::Firewalls::Rules.parse(input("tcp", "22", "custom")) }
    expect_raises(Hotdish::Firewalls::ValidationError, /rule 2/) { Hotdish::Firewalls::Rules.parse_all([input("tcp", "22"), input("tcp", "x")]) }
  end
end

describe Hotdish::Firewalls::Service do
  it "ships the starter firewalls" do
    VMSpec.setup
    Hotdish::Firewalls::Repo.rules(starter("Web").id).map(&.summary).should eq(["TCP 80 from anywhere", "TCP 443 from anywhere"])
    Hotdish::Firewalls::Repo.rules(starter("SSH from anywhere").id).map(&.summary).should eq(["TCP 22 from anywhere"])
    Hotdish::Firewalls::Repo.rules(starter("Tailscale only").id).map(&.summary).should eq(["Any from your tailnet"])
  end

  it "creates, renames and refuses duplicates" do
    VMSpec.setup
    firewall = Hotdish::Firewalls::Service.create("Postgres", [input("tcp", "5432", "10.0.0.0/24")], VMSpec.actor)
    Hotdish::Firewalls::Repo.rules(firewall.id).size.should eq(1)
    expect_raises(Hotdish::Firewalls::ValidationError, /already exists/) { Hotdish::Firewalls::Service.create("postgres", [] of Hotdish::Firewalls::RuleInput, VMSpec.actor) }
    expect_raises(Hotdish::Firewalls::ValidationError, /name/) { Hotdish::Firewalls::Service.create("  ", [] of Hotdish::Firewalls::RuleInput, VMSpec.actor) }
    updated, jobs = Hotdish::Firewalls::Service.update(firewall.id, "Database", [input("tcp", "5432"), input("icmp")], VMSpec.actor)
    updated.name.should eq("Database")
    jobs.should be_empty
    Hotdish::Firewalls::Repo.rules(firewall.id).map(&.protocol).should eq(["tcp", "icmp"])
  end

  it "applies the union of a vm's firewalls on the host at create time" do
    host = VMSpec.setup
    VMSpec.seed_pool
    vm = created_vm(host, firewall_ids: [starter("Web").id, starter("SSH from anywhere").id])
    rules = host.provisioned.first.firewall_rules.not_nil!
    rules.map { |rule| "#{rule.protocol} #{rule.port_from} #{rule.source}" }.sort.should eq(["tcp 22 any", "tcp 443 any", "tcp 80 any"])
    host.firewalls.last[0].should eq("web01")
    host.firewalls.last[3].not_nil!.size.should eq(3)
    Hotdish::Firewalls::Service.status(vm.id)[0].should eq(Hotdish::Firewalls::Status::Applied)
  end

  it "doesn't touch the host for vms without a firewall" do
    host = VMSpec.setup
    VMSpec.seed_pool
    vm = created_vm(host)
    host.provisioned.first.firewall_rules.should be_nil
    host.firewalls.should be_empty
    Hotdish::Firewalls::Service.status(vm.id)[0].should eq(Hotdish::Firewalls::Status::Off)
  end

  it "assigns firewalls to a vm and turns them off again" do
    host = VMSpec.setup
    VMSpec.seed_pool
    vm = created_vm(host)
    Hotdish::Firewalls::Service.assign(vm, [starter("Tailscale only").id], VMSpec.actor)
    VMSpec.wait_idle
    host.firewalls.last[3].not_nil!.map(&.source).should eq(["100.64.0.0/10"])
    host.firewalls.last[2].should eq([vm.ip_address.not_nil!])
    Hotdish::Firewalls::Service.status(vm.id)[0].should eq(Hotdish::Firewalls::Status::Applied)

    Hotdish::Firewalls::Service.assign(vm, [] of Int64, VMSpec.actor)
    VMSpec.wait_idle
    host.firewalls.last[3].should be_nil
    Hotdish::Firewalls::Service.status(vm.id)[0].should eq(Hotdish::Firewalls::Status::Off)
    last_job("vm.firewall").status.should eq("succeeded")
  end

  it "keeps a firewall with no rules as deny all inbound" do
    host = VMSpec.setup
    VMSpec.seed_pool
    empty = Hotdish::Firewalls::Service.create("Closed", [] of Hotdish::Firewalls::RuleInput, VMSpec.actor)
    vm = created_vm(host, firewall_ids: [empty.id])
    host.firewalls.last[3].should eq([] of Hotdish::HostTypes::FirewallRule)
    Hotdish::Firewalls::Service.status(vm.id)[0].should eq(Hotdish::Firewalls::Status::Applied)
  end

  it "re-applies an edited firewall to every vm using it" do
    host = VMSpec.setup
    VMSpec.seed_pool
    web = starter("Web")
    created_vm(host, "web01", [web.id])
    created_vm(host, "web02", [web.id])
    created_vm(host, "db01")
    host.firewalls.clear
    _, jobs = Hotdish::Firewalls::Service.update(web.id, "Web", [input("tcp", "80"), input("tcp", "443"), input("udp", "443")], VMSpec.actor)
    jobs.size.should eq(1)
    VMSpec.wait_idle
    host.firewalls.map(&.[0]).sort.should eq(["web01", "web02"])
    host.firewalls.each { |entry| entry[3].not_nil!.size.should eq(3) }
    Hotdish::Jobs.find(jobs.first).not_nil!.status.should eq("succeeded")
    Hotdish::Jobs.find(jobs.first).not_nil!.subject.should eq(Hotdish::Jobs::Subject.firewall(web.id, "Web"))
  end

  it "records a failure, fails the job and lets you retry" do
    host = VMSpec.setup
    VMSpec.seed_pool
    vm = created_vm(host)
    host.firewall_error = "local can't apply firewalls, update its agent"
    Hotdish::Firewalls::Service.assign(vm, [starter("Web").id], VMSpec.actor)
    VMSpec.wait_idle
    status, error = Hotdish::Firewalls::Service.status(vm.id)
    status.should eq(Hotdish::Firewalls::Status::Failed)
    error.not_nil!.should contain("update its agent")
    last_job("vm.firewall").status.should eq("failed")

    host.firewall_error = nil
    Hotdish::Firewalls::Service.retry(Hotdish::VMs::Repo.find!(vm.id), VMSpec.actor)
    VMSpec.wait_idle
    Hotdish::Firewalls::Service.status(vm.id)[0].should eq(Hotdish::Firewalls::Status::Applied)
  end

  it "still creates the vm when the firewall can't be applied" do
    host = VMSpec.setup
    VMSpec.seed_pool
    host.firewall_error = "update the agent"
    vm = created_vm(host, firewall_ids: [starter("Web").id])
    vm.status.should eq("ready")
    Hotdish::Firewalls::Service.status(vm.id)[0].should eq(Hotdish::Firewalls::Status::Failed)
  end

  it "won't delete a firewall that's in use" do
    host = VMSpec.setup
    VMSpec.seed_pool
    web = starter("Web")
    created_vm(host, "web01", [web.id])
    expect_raises(Hotdish::Firewalls::InUseError, /web01/) { Hotdish::Firewalls::Service.delete(web.id, VMSpec.actor) }
    ssh = starter("SSH from anywhere")
    Hotdish::Firewalls::Service.delete(ssh.id, VMSpec.actor)
    Hotdish::Firewalls::Repo.find?(ssh.id).should be_nil
  end

  it "refuses unknown firewall ids at create time" do
    VMSpec.setup
    VMSpec.seed_pool
    expect_raises(Hotdish::VMs::ValidationError, /doesn't exist/) { Hotdish::VMs::Service.create(VMSpec.params("web01", firewall_ids: [999_i64]), VMSpec.actor) }
  end

  it "queues interrupted firewall jobs again after a restart" do
    host = VMSpec.setup
    VMSpec.seed_pool
    vm = created_vm(host, firewall_ids: [starter("Web").id])
    host.firewalls.clear
    Hotdish.db.transaction { |conn| Hotdish::Firewalls::Repo.replace_rules(conn, starter("Web").id, [Hotdish::Firewalls::Rules.parse(input("tcp", "8080"))]) }
    Hotdish.db.writer.exec("INSERT INTO jobs (host_id, kind, params, actor, status, created_at) VALUES (1, 'firewall.apply', ?, 'josh', 'running', 1)", {"vm_ids" => vm.id.to_s}.to_json)
    Hotdish::VMs::Reconciler.run_on_boot
    VMSpec.wait_idle
    host.firewalls.map(&.[0]).should eq(["web01"])
  end
end
