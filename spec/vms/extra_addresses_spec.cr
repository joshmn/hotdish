require "./support/all"
require "yaml"

private def create_with(host : VMSpec::StubHost, name : String = "web01", extra_ipv4 : Int32 = 0, extra_ipv6 : Int32 = 0, extra_addresses : Array(String) = [] of String, os : String? = nil, ip_version : String = "both", address : String? = nil) : Hotdish::VMs::VM
  params = VMSpec.params(name, protect: false, os: os, ip_version: ip_version, address: address).copy_with(extra_ipv4: extra_ipv4, extra_ipv6: extra_ipv6, extra_addresses: extra_addresses)
  vm, job_id = Hotdish::VMs::Service.create(params, VMSpec.actor)
  VMSpec.wait_idle
  job = Hotdish::Jobs.find(job_id).not_nil!
  job.status.should eq("succeeded"), job.log
  Hotdish::VMs::Repo.find!(vm.id)
end

private def routes(yaml : String) : Array(YAML::Any)
  YAML.parse(yaml)["network"]["ethernets"]["eth0"]["routes"].as_a
end

describe "creating a VM with extra addresses" do
  it "reserves the extra addresses, sends them to the host and marks them used" do
    host = VMSpec.setup
    host.features << "network_extras"
    VMSpec.seed_pool
    vm = create_with(host, extra_ipv4: 2)
    network = host.provisioned.last.network
    network.address.should eq("10.0.0.2")
    network.extra.map(&.address).should eq(["10.0.0.3", "10.0.0.4"])
    network.addresses.should eq(["10.0.0.2", "10.0.0.3", "10.0.0.4"])
    held = Hotdish::VMs::IpPool.addresses_for(vm.id)
    held.map(&.state).uniq.should eq(["used"])
    held.map(&.is_primary).should eq([true, false, false])
    host.written.has_key?(Hotdish::VMs::Netplan::PATH).should be_false
  end

  it "lets the extra addresses through and writes them into the VM when the agent is too old to" do
    host = VMSpec.setup
    VMSpec.seed_pool
    vm = create_with(host, extra_ipv4: 1)
    host.filters.last.should eq({"web01", vm.mac, ["10.0.0.2", "10.0.0.3"]})
    netplan = host.written[Hotdish::VMs::Netplan::PATH][0]
    netplan.should contain("10.0.0.2/28")
    netplan.should contain("10.0.0.3/28")
    routes(netplan).size.should eq(1)
  end

  it "claims specific extra addresses and never hands one of them out as the main address" do
    host = VMSpec.setup
    host.features << "network_extras"
    VMSpec.seed_pool
    vm = create_with(host, extra_ipv4: 2, extra_addresses: ["10.0.0.2"])
    held = Hotdish::VMs::IpPool.addresses_for(vm.id)
    held.first.address.should eq("10.0.0.3")
    held.map(&.address).sort.should eq(["10.0.0.2", "10.0.0.3", "10.0.0.4"])
  end

  it "gives extra IPv6 addresses from the host's block" do
    host = VMSpec.setup
    host.features << "network_extras"
    VMSpec.seed_pool
    VMSpec.seed_ipv6
    vm = create_with(host, extra_ipv6: 2, extra_addresses: ["2001:db8:5:6::99"])
    network = host.provisioned.last.network
    network.ipv6.should_not be_nil
    network.extra.size.should eq(2)
    network.extra.map(&.address).should contain("2001:db8:5:6::99")
    Hotdish::VMs::IpPool.addresses_for(vm.id).count(&.ipv6?).should eq(3)
  end

  it "sends replies from an address with its own gateway back through that gateway" do
    host = VMSpec.setup
    VMSpec.seed_pool
    VMSpec.seed_pool(1_i64, "192.0.2.0/28", "192.0.2.1")
    create_with(host, extra_addresses: ["192.0.2.5"])
    yaml = YAML.parse(host.written[Hotdish::VMs::Netplan::PATH][0])["network"]["ethernets"]["eth0"]
    list = yaml["routes"].as_a
    list.size.should eq(3)
    list[0]["to"].as_s.should eq("default")
    list[0]["via"].as_s.should eq("10.0.0.1")
    list[0]["table"]?.should be_nil
    list[1]["via"].as_s.should eq("192.0.2.1")
    list[1]["table"].as_i.should eq(101)
    list[1]["on-link"].as_bool.should be_true
    list[2]["to"].as_s.should eq("192.0.2.0/28")
    list[2]["scope"].as_s.should eq("link")
    rule = yaml["routing-policy"].as_a.first
    rule["from"].as_s.should eq("192.0.2.5/32")
    rule["table"].as_i.should eq(101)
  end

  it "writes the policy routes into a NetworkManager VM after it boots, since cloud-init can't" do
    host = VMSpec.setup
    host.features << "network_extras"
    VMSpec.seed_pool
    VMSpec.seed_pool(1_i64, "192.0.2.0/28", "192.0.2.1")
    vm = create_with(host, extra_addresses: ["192.0.2.5"], os: "rocky-9")
    keyfile = host.written["/etc/NetworkManager/system-connections/hotdish-main.nmconnection"][0]
    keyfile.should contain("address1=10.0.0.2/28")
    keyfile.should contain("address2=192.0.2.5/28")
    keyfile.should contain("gateway=10.0.0.1")
    keyfile.should contain("route1=0.0.0.0/0,192.0.2.1")
    keyfile.should contain("route1_options=onlink=true,table=101")
    keyfile.should contain("routing-rule1=priority 100 from 192.0.2.5/32 table 101")
    host.execs.should contain(["/bin/bash", "-c", Hotdish::GuestNet::Scripts::NM_ACTIVATE, "hotdish", vm.mac, Hotdish::GuestNet::Keyfile.main_uuid(vm.mac)])
  end

  it "leaves a NetworkManager VM alone when every address shares the gateway" do
    host = VMSpec.setup
    host.features << "network_extras"
    VMSpec.seed_pool
    create_with(host, extra_ipv4: 1, os: "rocky-9")
    host.written.has_key?("/etc/NetworkManager/system-connections/hotdish-main.nmconnection").should be_false
  end

  it "refuses extras that don't fit the request and reserves nothing" do
    host = VMSpec.setup
    VMSpec.seed_pool
    VMSpec.seed_ipv6
    expect_raises(Hotdish::VMs::ValidationError, /IPv6-only/) do
      Hotdish::VMs::Service.create(VMSpec.params("a", ip_version: "ipv6").copy_with(extra_ipv4: 1), VMSpec.actor)
    end
    expect_raises(Hotdish::VMs::ValidationError, /IPv4-only/) do
      Hotdish::VMs::Service.create(VMSpec.params("b", ip_version: "ipv4").copy_with(extra_ipv6: 1), VMSpec.actor)
    end
    expect_raises(Hotdish::VMs::ValidationError, /already the main address/) do
      Hotdish::VMs::Service.create(VMSpec.params("c", address: "10.0.0.5").copy_with(extra_addresses: ["10.0.0.5"]), VMSpec.actor)
    end
    expect_raises(Hotdish::VMs::ValidationError, /only be listed once/) do
      Hotdish::VMs::Service.create(VMSpec.params("d").copy_with(extra_addresses: ["10.0.0.5", "10.0.0.5"]), VMSpec.actor)
    end
    expect_raises(Hotdish::VMs::ValidationError, /isn't an IP address/) do
      Hotdish::VMs::Service.create(VMSpec.params("e").copy_with(extra_addresses: ["nope"]), VMSpec.actor)
    end
    expect_raises(Hotdish::VMs::PoolEmptyError, /14 free addresses/) do
      Hotdish::VMs::Service.create(VMSpec.params("f").copy_with(extra_ipv4: 13), VMSpec.actor)
    end
    host.provisioned.should be_empty
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM ips WHERE state != 'free' AND state != 'excluded'", as: Int64).should eq(0)
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM vms", as: Int64).should eq(0)
  end
end

describe "moving addresses around a VM with extras" do
  it "keeps the extras when the main address changes" do
    host = VMSpec.setup
    VMSpec.seed_pool
    vm = create_with(host, extra_ipv4: 1)
    host.apply_switches_address = nil
    job = Hotdish::VMs::Service.change_ip(vm, "10.0.0.9", VMSpec.actor)
    host.interfaces["web01"] = [Hotdish::HostTypes::GuestInterface.new("eth0", vm.mac, ["10.0.0.9/28", "10.0.0.3/28"])]
    VMSpec.wait_idle
    Hotdish::Jobs.find(job).not_nil!.status.should eq("succeeded")
    Hotdish::VMs::IpPool.addresses_for(vm.id).map(&.address).should eq(["10.0.0.9", "10.0.0.3"])
    host.filters.last[2].should eq(["10.0.0.9", "10.0.0.3"])
  end

  it "stops at the most addresses a VM can have" do
    host = VMSpec.setup
    VMSpec.seed_pool
    vm = create_with(host)
    (Hotdish::VMs::Networking::MAX_ADDRESSES - 1).times do |index|
      Hotdish.db.writer.exec("INSERT INTO ips (subnet_id, address, position, state, vm_id) VALUES (1, ?, ?, 'used', ?)", "10.9.#{index // 250}.#{index % 250}", 1000 + index, vm.id)
    end
    expect_raises(Hotdish::VMs::ValidationError, /as many as a VM can have/) { Hotdish::VMs::Service.add_ip(vm, nil, VMSpec.actor) }
  end
end

describe "policy routes for IPv6 extras" do
  it "gives an IPv6 extra from another block its own table in netplan and the keyfile" do
    v6 = Hotdish::VMs::Netplan::Family.new([
      Hotdish::VMs::Netplan::Entry.new("2001:db8:5:6::10", 64, "fe80::1", true),
      Hotdish::VMs::Netplan::Entry.new("2a01:4f8:1:2::77", 128, "2a01:4f8:1:2::2", true),
    ], "fe80::1", ["2606:4700:4700::1111"], true)
    yaml = YAML.parse(Hotdish::VMs::Netplan.render("52:54:00:aa:bb:01", [Hotdish::VMs::Netplan::Entry.new("10.0.0.5", 24)], "10.0.0.1", ["1.1.1.1"], false, v6))
    eth = yaml["network"]["ethernets"]["eth0"]
    eth["routes"].as_a.map { |route| {route["via"]?.try(&.as_s), route["table"]?.try(&.as_i)} }.should eq([{"10.0.0.1", nil}, {"fe80::1", nil}, {"2a01:4f8:1:2::2", 101}])
    eth["routing-policy"].as_a.map { |rule| rule["from"].as_s }.should eq(["2a01:4f8:1:2::77/128"])

    keyfile = Hotdish::GuestNet::Keyfile.main("52:54:00:aa:bb:01", [Hotdish::GuestNet::Keyfile::Address.new("10.0.0.5", 24)], "10.0.0.1", [] of String, false,
      Hotdish::GuestNet::Keyfile::V6.new([
        Hotdish::GuestNet::Keyfile::Address.new("2001:db8:5:6::10", 64, "fe80::1", true),
        Hotdish::GuestNet::Keyfile::Address.new("2a01:4f8:1:2::77", 128, "2a01:4f8:1:2::2", true),
      ], "fe80::1", [] of String))
    ipv6 = keyfile.split("[ipv6]").last
    ipv6.should contain("route1=::/0,fe80::1")
    ipv6.should contain("route2=::/0,2a01:4f8:1:2::2")
    ipv6.should contain("route2_options=onlink=true,table=101")
    ipv6.should contain("routing-rule1=priority 100 from 2a01:4f8:1:2::77/128 table 101")
    keyfile.split("[ipv6]").first.should_not contain("routing-rule")
  end

  it "renders exactly what it did before when every address shares a gateway" do
    single = Hotdish::VMs::Netplan.render("52:54:00:aa:bb:01", [Hotdish::VMs::Netplan::Entry.new("10.0.0.5", 24), Hotdish::VMs::Netplan::Entry.new("10.0.0.6", 24)], "10.0.0.1", ["1.1.1.1"], true)
    single.should contain("      routes:\n        - to: default\n          via: \"10.0.0.1\"\n          on-link: true\n      nameservers:")
    single.should_not contain("table")
  end
end

describe "settling an interrupted IPv6 change" do
  it "swaps the IPv6 address and leaves the IPv4 main address alone" do
    host = VMSpec.setup
    VMSpec.seed_pool
    VMSpec.seed_ipv6
    vm = create_with(host)
    old6 = Hotdish::VMs::IpPool.ipv6_for(vm.id).not_nil!
    fresh = Hotdish::VMs::IpPool.reserve_ipv6(1_i64, vm.id, "2001:db8:5:6::beef")
    job_id = Hotdish.db.writer.exec("INSERT INTO jobs (host_id, vm_id, vm_name, kind, status, actor) VALUES (1, ?, 'web01', 'vm.change_ip', 'running', 'josh')", vm.id).last_insert_id
    host.interfaces["web01"] = [Hotdish::HostTypes::GuestInterface.new("eth0", vm.mac, ["10.0.0.2/28", "#{fresh.address}/64"])]
    Hotdish::VMs::Reconciler.run_on_boot
    held = Hotdish::VMs::IpPool.addresses_for(vm.id)
    held.map(&.address).should eq(["10.0.0.2", fresh.address])
    held.first.is_primary.should be_true
    held.map(&.state).uniq.should eq(["used"])
    held.map(&.address).should_not contain(old6.address)
    Hotdish::Jobs.find(job_id).not_nil!.status.should eq("failed")
  end
end
