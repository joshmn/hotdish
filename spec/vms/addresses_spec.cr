require "./support/all"
require "yaml"

alias AddrPool = Hotdish::VMs::IpPool

private def texts(values : Array(UInt32)) : Array(String)
  values.map { |value| Hotdish::VMs::IPv4.format(value) }
end

private def add(input : String, gateway : String = "203.0.113.1", macs : Hash(String, String) = {} of String => String) : Int64
  AddrPool.add_addresses(1_i64, input, gateway, ["1.1.1.1"], macs, VMSpec.actor)
end

private def service : Hotdish::VMs::Service.class
  Hotdish::VMs::Service
end

private def make_vm(host : VMSpec::StubHost, name : String = "web01", address : String? = nil) : Hotdish::VMs::VM
  vm, _ = Hotdish::VMs::Service.create(VMSpec.params(name, address: address, protect: false), VMSpec.actor)
  VMSpec.wait_idle
  host.calls.clear
  host.execs.clear
  host.filters.clear
  host.written.clear
  Hotdish::VMs::Repo.find!(vm.id)
end

describe "pool input parsing" do
  it "parses singles on separate lines and separated by commas" do
    parsed = AddrPool.parse_input("203.0.113.5\n203.0.113.7, 203.0.113.6 ,203.0.113.5")
    texts(parsed.addresses).should eq(["203.0.113.5", "203.0.113.6", "203.0.113.7"])
    parsed.blocks.should be_empty
  end

  it "parses full ranges and last octet shorthand" do
    texts(AddrPool.parse_input("203.0.113.10-203.0.113.12").addresses).should eq(["203.0.113.10", "203.0.113.11", "203.0.113.12"])
    texts(AddrPool.parse_input("203.0.113.10-12").addresses).should eq(["203.0.113.10", "203.0.113.11", "203.0.113.12"])
    texts(AddrPool.parse_input("203.0.113.10 - 12").addresses).should eq(["203.0.113.10", "203.0.113.11", "203.0.113.12"])
    texts(AddrPool.parse_input("203.0.113.250-203.0.114.1").addresses).size.should eq(8)
  end

  it "parses cidr blocks" do
    parsed = AddrPool.parse_input("198.51.100.0/28")
    parsed.blocks.map(&.to_s).should eq(["198.51.100.0/28"])
    parsed.addresses.should be_empty
  end

  it "parses a mix" do
    parsed = AddrPool.parse_input("198.51.100.0/29\n203.0.113.5, 203.0.113.20-22")
    parsed.blocks.map(&.to_s).should eq(["198.51.100.0/29"])
    texts(parsed.addresses).should eq(["203.0.113.5", "203.0.113.20", "203.0.113.21", "203.0.113.22"])
  end

  it "explains junk in plain language" do
    expect_raises(Hotdish::VMs::ValidationError, /"banana" isn't an IP address/) { AddrPool.parse_input("203.0.113.5, banana") }
    expect_raises(Hotdish::VMs::ValidationError, /"203.0.113.300"/) { AddrPool.parse_input("203.0.113.300") }
    expect_raises(Hotdish::VMs::ValidationError, /goes backwards/) { AddrPool.parse_input("203.0.113.20-10") }
    expect_raises(Hotdish::VMs::ValidationError, /"203.0.113.10-x"/) { AddrPool.parse_input("203.0.113.10-x") }
    expect_raises(Hotdish::VMs::ValidationError, /isn't a block/) { AddrPool.parse_input("203.0.113.0/40") }
    expect_raises(Hotdish::VMs::ValidationError, /too big/) { AddrPool.parse_input("10.0.0.0/16") }
    expect_raises(Hotdish::VMs::ValidationError, /enter at least one address/) { AddrPool.parse_input("  \n ") }
    expect_raises(Hotdish::VMs::ValidationError, /Split it up/) { AddrPool.parse_input("10.0.0.0-10.0.100.0") }
  end

  it "rejects overlapping blocks and singles that sit inside a block" do
    expect_raises(Hotdish::VMs::ValidationError, /overlap/) { AddrPool.parse_input("10.0.0.0/24, 10.0.0.0/25") }
    expect_raises(Hotdish::VMs::ValidationError, /already part of/) { AddrPool.parse_input("10.0.0.0/24, 10.0.0.9") }
  end
end

describe "prefix derivation" do
  it "uses the smallest block holding the gateway and the addresses when it is a /24 or narrower" do
    values = AddrPool.parse_input("203.0.113.4").addresses
    AddrPool.derive_prefix(values, Hotdish::VMs::IPv4.parse("203.0.113.1")).should eq({29, false})
    spread = AddrPool.parse_input("203.0.113.10-20, 203.0.113.200").addresses
    AddrPool.derive_prefix(spread, Hotdish::VMs::IPv4.parse("203.0.113.1")).should eq({24, false})
  end

  it "falls back to /32 and on-link when that block would be wider than a /24" do
    values = AddrPool.parse_input("203.0.113.5, 203.0.114.5").addresses
    AddrPool.derive_prefix(values, Hotdish::VMs::IPv4.parse("203.0.113.1")).should eq({32, true})
    far = AddrPool.parse_input("203.0.113.5").addresses
    AddrPool.derive_prefix(far, Hotdish::VMs::IPv4.parse("10.0.0.1")).should eq({32, true})
  end
end

describe Hotdish::VMs::IpPool do
  it "stores a list pool with its derived prefix and a readable label" do
    id = add("203.0.113.10-203.0.113.14, 203.0.113.30")
    subnet = AddrPool.find_subnet?(id).not_nil!
    subnet.kind.should eq("list")
    subnet.prefix.should eq(27)
    subnet.on_link.should be_false
    subnet.cidr.should eq("203.0.113.10 to 203.0.113.30 (6 addresses)")
    AddrPool.addresses(id).map(&.address).should eq(["203.0.113.10", "203.0.113.11", "203.0.113.12", "203.0.113.13", "203.0.113.14", "203.0.113.30"])
    AddrPool.addresses(id).first.prefix.should eq(27)
  end

  it "marks far gateways on-link with a /32" do
    id = add("203.0.113.10, 203.0.113.11", "10.99.0.1")
    subnet = AddrPool.find_subnet?(id).not_nil!
    {subnet.prefix, subnet.on_link}.should eq({32, true})
    AddrPool.addresses(id).first.on_link.should be_true
  end

  it "excludes the gateway when it is one of the addresses" do
    id = add("203.0.113.1-203.0.113.4")
    AddrPool.addresses(id).map(&.state).should eq(["excluded", "free", "free", "free"])
    AddrPool.free_count(1_i64).should eq(3)
  end

  it "makes each cidr its own block with its own prefix and returns the first subnet" do
    id = add("198.51.100.0/28, 203.0.113.5", "198.51.100.1")
    first = AddrPool.find_subnet?(id).not_nil!
    first.kind.should eq("block")
    first.prefix.should eq(28)
    AddrPool.subnets(1_i64).size.should eq(2)
    AddrPool.subnets(1_i64).map(&.kind).should eq(["block", "list"])
    AddrPool.subnets(1_i64).last.on_link.should be_true
  end

  it "keeps a block whose gateway is outside it on-link" do
    id = add("198.51.100.0/30", "203.0.113.1")
    subnet = AddrPool.find_subnet?(id).not_nil!
    {subnet.prefix, subnet.on_link}.should eq({30, true})
  end

  it "refuses addresses that are already in another pool and keeps nothing on failure" do
    add("203.0.113.10-12")
    expect_raises(Hotdish::VMs::ValidationError, "203.0.113.11 is already in another pool") { add("203.0.113.20, 203.0.113.11") }
    AddrPool.subnets(1_i64).size.should eq(1)
    VMSpec.seed_pool(cidr: "10.0.0.0/28", gateway: "10.0.0.1")
    expect_raises(Hotdish::VMs::ValidationError, /already in another pool/) { add("10.0.0.5") }
  end

  it "validates the gateway and dns in plain language" do
    expect_raises(Hotdish::VMs::ValidationError, "the gateway isn't a valid IP address") { add("203.0.113.5", "gateway") }
    expect_raises(Hotdish::VMs::ValidationError, /isn't a valid DNS server/) do
      AddrPool.add_addresses(1_i64, "203.0.113.5", "203.0.113.1", ["dns.example"], {} of String => String, VMSpec.actor)
    end
    expect_raises(Hotdish::VMs::ValidationError, /at least one DNS/) do
      AddrPool.add_addresses(1_i64, "203.0.113.5", "203.0.113.1", [] of String, {} of String => String, VMSpec.actor)
    end
    expect_raises(Hotdish::VMs::ValidationError, /gateway can't be the only address/) { add("203.0.113.1") }
  end

  it "stores provider macs and validates them" do
    id = add("203.0.113.10-11", "203.0.113.1", {"203.0.113.10" => "00:16:3E:AA:BB:CC"})
    rows = AddrPool.addresses(id)
    rows.first.provider_mac.should eq("00:16:3e:aa:bb:cc")
    rows.last.provider_mac.should be_nil
    expect_raises(Hotdish::VMs::ValidationError, /doesn't look like a MAC/) { add("203.0.113.50", "203.0.113.1", {"203.0.113.50" => "nope"}) }
    expect_raises(Hotdish::VMs::ValidationError, /isn't one of the addresses/) { add("203.0.113.60", "203.0.113.1", {"203.0.113.99" => "00:16:3e:aa:bb:cc"}) }
  end

  it "removes a free address, drops an emptied pool, and refuses addresses in use" do
    host = VMSpec.setup
    id = add("203.0.113.10-11", "203.0.113.1")
    rows = AddrPool.addresses(id)
    vm = make_vm(host)
    used = AddrPool.address_for(vm.id).not_nil!
    expect_raises(Hotdish::VMs::Error, /in use/) { AddrPool.remove_address(used.id, VMSpec.actor) }
    other = AddrPool.addresses(used.subnet_id).find { |row| row.state == "free" }.not_nil!
    AddrPool.remove_address(other.id, VMSpec.actor)
    AddrPool.find_address?(1_i64, other.address).should be_nil
    lone = add("198.51.100.77", "198.51.100.1")
    only = AddrPool.addresses(lone).first
    AddrPool.remove_address(only.id, VMSpec.actor)
    AddrPool.find_subnet?(lone).should be_nil
    expect_raises(Hotdish::VMs::NotFoundError) { AddrPool.remove_address(only.id, VMSpec.actor) }
  end
end

describe Hotdish::VMs::Netplan do
  it "renders several addresses with their own prefixes and an on-link route" do
    entries = [Hotdish::VMs::Netplan::Entry.new("203.0.113.10", 32), Hotdish::VMs::Netplan::Entry.new("203.0.113.11", 32)]
    yaml = YAML.parse(Hotdish::VMs::Netplan.render("52:54:00:aa:bb:01", entries, "10.99.0.1", ["1.1.1.1"], true))
    eth0 = yaml["network"]["ethernets"]["eth0"]
    eth0["addresses"].as_a.map(&.as_s).should eq(["203.0.113.10/32", "203.0.113.11/32"])
    route = eth0["routes"].as_a.first
    route["via"].as_s.should eq("10.99.0.1")
    route["on-link"].as_bool.should be_true
  end

  it "leaves on-link out when the gateway is on the subnet" do
    yaml = YAML.parse(Hotdish::VMs::Netplan.render("52:54:00:aa:bb:01", "10.0.0.5", 24, "10.0.0.1", ["1.1.1.1"]))
    yaml["network"]["ethernets"]["eth0"]["routes"].as_a.first.as_h.has_key?("on-link").should be_false
  end
end

describe "provider macs on VMs" do
  it "uses the provider mac of the main address and passes on_link to the provision spec" do
    host = VMSpec.setup
    add("203.0.113.10-11", "10.99.0.1", {"203.0.113.10" => "00:16:3e:aa:bb:cc"})
    vm, _ = Hotdish::VMs::Service.create(VMSpec.params("web01", address: "203.0.113.10"), VMSpec.actor)
    VMSpec.wait_idle
    vm.mac.should eq("00:16:3e:aa:bb:cc")
    host.provisioned.first.network.mac.should eq("00:16:3e:aa:bb:cc")
    host.provisioned.first.network.on_link.should be_true
    host.provisioned.first.network.prefix.should eq(32)
  end

  it "gives a random mac to an address without one" do
    VMSpec.setup
    add("203.0.113.10-11", "10.99.0.1", {"203.0.113.10" => "00:16:3e:aa:bb:cc"})
    vm, _ = Hotdish::VMs::Service.create(VMSpec.params("web01", address: "203.0.113.11"), VMSpec.actor)
    vm.mac.should start_with("52:54:00")
    VMSpec.wait_idle
  end

  it "adds an address from a second pool that has no provider mac" do
    host = VMSpec.setup
    VMSpec.seed_pool(cidr: "10.0.0.0/28", gateway: "10.0.0.1")
    vm = make_vm(host)
    add("203.0.113.10-11", "203.0.113.1", {"203.0.113.10" => "00:16:3e:aa:bb:cc"})
    host.interfaces["web01"] = [Hotdish::HostTypes::GuestInterface.new("eth0", vm.mac, ["10.0.0.2", "203.0.113.11"])]
    service.add_ip(vm, "203.0.113.11", VMSpec.actor)
    VMSpec.wait_idle
    Hotdish::VMs::Repo.addresses(vm.id).map(&.address).should contain("203.0.113.11")
  end

  it "refuses an address that needs its own network card as an extra address" do
    host = VMSpec.setup
    VMSpec.seed_pool(cidr: "10.0.0.0/28", gateway: "10.0.0.1")
    vm = make_vm(host)
    add("203.0.113.10", "203.0.113.1", {"203.0.113.10" => "00:16:3e:aa:bb:cc"})
    error = expect_raises(Hotdish::VMs::ValidationError) { service.add_ip(vm, "203.0.113.10", VMSpec.actor) }
    error.message.to_s.should eq("this address needs its own network card from your provider, so it can only be a VM's main address")
    AddrPool.find_address?(1_i64, "203.0.113.10").not_nil!.state.should eq("free")
  end
end

describe "multiple addresses per VM" do
  it "adds an address: netplan lists both, the filter gets both, and it ends used" do
    host = VMSpec.setup
    VMSpec.seed_pool
    vm = make_vm(host)
    host.apply_switches_address = nil
    host.interfaces["web01"] = [Hotdish::HostTypes::GuestInterface.new("eth0", vm.mac, [vm.ip_address.not_nil!, "10.0.0.3"])]
    job_id = service.add_ip(vm, nil, VMSpec.actor)
    VMSpec.wait_idle
    Hotdish::Jobs.find(job_id).not_nil!.status.should eq("succeeded")
    addresses = Hotdish::VMs::Repo.addresses(vm.id)
    addresses.map(&.address).should eq(["10.0.0.2", "10.0.0.3"])
    addresses.map(&.state).should eq(["used", "used"])
    addresses.map(&.is_primary).should eq([true, false])
    yaml = YAML.parse(host.written["/etc/netplan/50-hotdish.yaml"][0])
    yaml["network"]["ethernets"]["eth0"]["addresses"].as_a.map(&.as_s).should eq(["10.0.0.2/28", "10.0.0.3/28"])
    host.filters.map(&.[2]).should eq([["10.0.0.2", "10.0.0.3"]])
    Hotdish::VMs::Repo.find!(vm.id).ip_address.should eq("10.0.0.2")
  end

  it "adds a specific address from the host pool and refuses ones that aren't there" do
    host = VMSpec.setup
    VMSpec.seed_pool
    vm = make_vm(host)
    host.interfaces["web01"] = [Hotdish::HostTypes::GuestInterface.new("eth0", vm.mac, ["10.0.0.2", "10.0.0.9"])]
    service.add_ip(vm, "10.0.0.9", VMSpec.actor)
    VMSpec.wait_idle
    Hotdish::VMs::Repo.addresses(vm.id).map(&.address).should eq(["10.0.0.2", "10.0.0.9"])
    expect_raises(Hotdish::VMs::ValidationError, /in any subnet/) { service.add_ip(vm, "172.16.0.5", VMSpec.actor) }
    expect_raises(Hotdish::VMs::ValidationError, /already in use/) { service.add_ip(vm, "10.0.0.9", VMSpec.actor) }
  end

  it "frees the reserved address and puts the config back when the guest never shows it" do
    host = VMSpec.setup
    VMSpec.seed_pool
    vm = make_vm(host)
    job_id = service.add_ip(vm, "10.0.0.9", VMSpec.actor)
    VMSpec.wait_idle
    Hotdish::Jobs.find(job_id).not_nil!.status.should eq("failed")
    AddrPool.find_address?(1_i64, "10.0.0.9").not_nil!.state.should eq("free")
    Hotdish::VMs::Repo.addresses(vm.id).map(&.address).should eq(["10.0.0.2"])
    host.filters.last[2].should eq(["10.0.0.2"])
  end

  it "refuses to add while the agent is dead" do
    host = VMSpec.setup
    VMSpec.seed_pool
    vm = make_vm(host)
    host.agent_alive = false
    expect_raises(Hotdish::VMs::AgentDeadError, /VNC console/) { service.add_ip(vm, nil, VMSpec.actor) }
    Hotdish::VMs::Repo.addresses(vm.id).size.should eq(1)
  end

  it "removes an extra address, rewrites netplan and the filter, and frees it" do
    host = VMSpec.setup
    VMSpec.seed_pool
    vm = make_vm(host)
    host.interfaces["web01"] = [Hotdish::HostTypes::GuestInterface.new("eth0", vm.mac, ["10.0.0.2", "10.0.0.3"])]
    service.add_ip(vm, nil, VMSpec.actor)
    VMSpec.wait_idle
    host.filters.clear
    job_id = service.remove_ip(vm, "10.0.0.3", VMSpec.actor)
    VMSpec.wait_idle
    Hotdish::Jobs.find(job_id).not_nil!.status.should eq("succeeded")
    Hotdish::VMs::Repo.addresses(vm.id).map(&.address).should eq(["10.0.0.2"])
    YAML.parse(host.written["/etc/netplan/50-hotdish.yaml"][0])["network"]["ethernets"]["eth0"]["addresses"].as_a.map(&.as_s).should eq(["10.0.0.2/28"])
    host.filters.map(&.[2]).should eq([["10.0.0.2"]])
    AddrPool.find_address?(1_i64, "10.0.0.3").not_nil!.state.should eq("free")
  end

  it "protects the main address and unknown addresses" do
    host = VMSpec.setup
    VMSpec.seed_pool
    vm = make_vm(host)
    error = expect_raises(Hotdish::VMs::ValidationError, /main address/) { service.remove_ip(vm, "10.0.0.2", VMSpec.actor) }
    error.message.to_s.should contain("Change the main address instead")
    expect_raises(Hotdish::VMs::ValidationError, /doesn't use/) { service.remove_ip(vm, "10.0.0.9", VMSpec.actor) }
    expect_raises(Hotdish::VMs::ValidationError, /doesn't look like/) { service.remove_ip(vm, "nope", VMSpec.actor) }
    AddrPool.address_for(vm.id).not_nil!.state.should eq("used")
  end

  it "keeps extra addresses when the main address changes" do
    host = VMSpec.setup
    VMSpec.seed_pool
    vm = make_vm(host)
    host.interfaces["web01"] = [Hotdish::HostTypes::GuestInterface.new("eth0", vm.mac, ["10.0.0.2", "10.0.0.3"])]
    service.add_ip(vm, nil, VMSpec.actor)
    VMSpec.wait_idle
    host.apply_switches_address = nil
    host.interfaces["web01"] = [Hotdish::HostTypes::GuestInterface.new("eth0", vm.mac, ["10.0.0.2", "10.0.0.3", "10.0.0.9"])]
    host.filters.clear
    service.change_ip(vm, "10.0.0.9", VMSpec.actor)
    VMSpec.wait_idle
    addresses = Hotdish::VMs::Repo.addresses(vm.id)
    addresses.map(&.address).should eq(["10.0.0.9", "10.0.0.3"])
    addresses.map(&.is_primary).should eq([true, false])
    Hotdish::VMs::Repo.find!(vm.id).ip_address.should eq("10.0.0.9")
    YAML.parse(host.written["/etc/netplan/50-hotdish.yaml"][0])["network"]["ethernets"]["eth0"]["addresses"].as_a.map(&.as_s).should eq(["10.0.0.9/28", "10.0.0.3/28"])
    host.filters.map(&.[2]).should eq([["10.0.0.9", "10.0.0.3"]])
    AddrPool.find_address?(1_i64, "10.0.0.2").not_nil!.state.should eq("free")
  end

  it "releases every address when the VM is deleted and forgets them in known_hosts" do
    host = VMSpec.setup
    VMSpec.seed_pool
    vm = make_vm(host)
    host.interfaces["web01"] = [Hotdish::HostTypes::GuestInterface.new("eth0", vm.mac, ["10.0.0.2", "10.0.0.3"])]
    service.add_ip(vm, nil, VMSpec.actor)
    VMSpec.wait_idle
    File.write(Hotdish::Keys.known_hosts_path, "x\n")
    free_before = AddrPool.free_count(1_i64)
    service.delete(vm, "web01", VMSpec.actor)
    VMSpec.wait_idle
    AddrPool.free_count(1_i64).should eq(free_before + 2)
    runner = Hotdish::Shell.runner.as(SpecSupport::FakeRunner)
    runner.ran?("ssh-keygen", "-R", "10.0.0.3", "-f", Hotdish::Keys.known_hosts_path).should be_true
  end

  it "reports a mismatch for each missing address in drift" do
    host = VMSpec.setup
    VMSpec.seed_pool
    vm = make_vm(host)
    host.interfaces["web01"] = [Hotdish::HostTypes::GuestInterface.new("eth0", vm.mac, ["10.0.0.2", "10.0.0.3"])]
    service.add_ip(vm, nil, VMSpec.actor)
    VMSpec.wait_idle
    Hotdish::VMs::Drift.report(1_i64).ip_mismatches.should be_empty
    host.interfaces["web01"] = [Hotdish::HostTypes::GuestInterface.new("eth0", vm.mac, ["10.0.0.2"])]
    mismatches = Hotdish::VMs::Drift.report(1_i64).ip_mismatches
    mismatches.map(&.expected).should eq(["10.0.0.3"])
  end

  it "settles an interrupted add: used when the guest has it, released when it doesn't" do
    host = VMSpec.setup
    VMSpec.seed_pool
    vm = make_vm(host)
    pending = AddrPool.reserve(1_i64, vm.id, "10.0.0.9", false, vm.mac)
    Hotdish.db.writer.exec("INSERT INTO jobs (host_id, vm_id, vm_name, kind, status, actor) VALUES (1, ?, 'web01', 'vm.add_ip', 'running', 'josh')", vm.id)
    host.interfaces["web01"] = [Hotdish::HostTypes::GuestInterface.new("eth0", vm.mac, ["10.0.0.2", "10.0.0.9"])]
    Hotdish::VMs::Reconciler.run_on_boot
    AddrPool.find_address?(1_i64, "10.0.0.9").not_nil!.state.should eq("used")
    host.filters.last[2].should eq(["10.0.0.2", "10.0.0.9"])

    AddrPool.release_address(pending.id)
    AddrPool.reserve(1_i64, vm.id, "10.0.0.8", false, vm.mac)
    Hotdish.db.writer.exec("INSERT INTO jobs (host_id, vm_id, vm_name, kind, status, actor) VALUES (1, ?, 'web01', 'vm.add_ip', 'running', 'josh')", vm.id)
    Hotdish::VMs::Reconciler.run_on_boot
    AddrPool.find_address?(1_i64, "10.0.0.8").not_nil!.state.should eq("free")
  end
end
