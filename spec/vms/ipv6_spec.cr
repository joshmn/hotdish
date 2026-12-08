require "./support/all"
require "yaml"

alias V6Pool = Hotdish::VMs::IpPool
alias V6 = Hotdish::VMs::IPv6

private def v6_vm(name : String) : Int64
  Hotdish.db.writer.exec(
    "INSERT INTO vms (host_id, name, mac, image_id, vcpus, ram_mb, disk_gb) VALUES (1, ?, ?, 1, 1, 512, 10)",
    name, "52:54:00:#{Random::Secure.hex(1)}:#{Random::Secure.hex(1)}:#{Random::Secure.hex(1)}"
  ).last_insert_id
end

private def ready_vm(host : VMSpec::StubHost, name : String = "web01", ip_version : String = "both") : Hotdish::VMs::VM
  vm, _ = Hotdish::VMs::Service.create(VMSpec.params(name, protect: false, ip_version: ip_version), VMSpec.actor)
  VMSpec.wait_idle
  host.calls.clear
  host.execs.clear
  host.filters.clear
  host.written.clear
  Hotdish::VMs::Repo.find!(vm.id)
end

describe Hotdish::VMs::IPv6 do
  it "parses and writes addresses the short way" do
    V6.format(V6.parse("2001:0db8:0000:0000:0000:0000:0000:0001")).should eq("2001:db8::1")
    V6.format(V6.parse("2001:db8:0:0:1:0:0:1")).should eq("2001:db8::1:0:0:1")
    V6.format(V6.parse("2001:db8:5:ff:ff:ff:ff:ff")).should eq("2001:db8:5:ff:ff:ff:ff:ff")
    V6.format(V6.parse("::")).should eq("::")
    V6.format(V6.parse("::1")).should eq("::1")
    V6.format(V6.parse("fe80::1%eth0")).should eq("fe80::1")
    V6.format(V6.parse("2001:DB8::A")).should eq("2001:db8::a")
    V6.format(V6.parse("2001:db8:0:1:0:0:0:0")).should eq("2001:db8:0:1::")
  end

  it "rejects junk" do
    ["", "1.2.3.4", "2001:db8::1::2", "2001:db8:::1", "12345::1", "g::1", "1:2:3:4:5:6:7:8:9", "1:2:3"].each do |bad|
      V6.parse?(bad).should be_nil
    end
  end

  it "does block math" do
    block = V6::Cidr.parse("2001:db8:5:6:7::/64")
    block.to_s.should eq("2001:db8:5:6::/64")
    block.contains?("2001:db8:5:6::abcd").should be_true
    block.contains?("2001:db8:5:7::1").should be_false
    V6.format(block.last).should eq("2001:db8:5:6:ffff:ffff:ffff:ffff")
    V6.link_local?("fe80::1").should be_true
    V6.link_local?("2001:db8::1").should be_false
    V6.family("2001:db8::1").should eq(6)
    V6.family("10.0.0.1").should eq(4)
    V6.family("nope").should be_nil
    V6.normalize_any("2001:DB8::0001").should eq("2001:db8::1")
    V6.normalize_any("10.0.0.1").should eq("10.0.0.1")
  end
end

describe "IPv6 blocks" do
  it "adds an on-link block with a link-local gateway and IPv6 DNS" do
    VMSpec.setup
    id = VMSpec.seed_ipv6
    subnet = V6Pool.find_subnet?(id).not_nil!
    subnet.family.should eq(6)
    subnet.ipv6?.should be_true
    subnet.routed.should be_false
    subnet.cidr.should eq("2001:db8:5:6::/64")
    subnet.gateway.should eq("fe80::1")
    subnet.dns.should eq(["2606:4700:4700::1111"])
    V6Pool.addresses(id).should be_empty
    V6Pool.free_count(1_i64).should eq(0)
    Hotdish.db.reader.scalar("SELECT COUNT(*) FROM audit_log WHERE action = 'ip_pool.add_ipv6_block'").as(Int64).should eq(1)
  end

  it "accepts a gateway outside the block for on-link, the way OVH does it" do
    VMSpec.setup
    id = VMSpec.seed_ipv6(cidr: "2607:5300:adce:f2cd::/64", gateway: "2607:5300:adce:f2ff:ff:ff:ff:ff")
    V6Pool.find_subnet?(id).not_nil!.gateway.should eq("2607:5300:adce:f2ff:ff:ff:ff:ff")
  end

  it "wants the server's own address as the gateway of a routed block" do
    VMSpec.setup
    expect_raises(Hotdish::VMs::ValidationError, /this host's own address/) do
      VMSpec.seed_ipv6(cidr: "2a01:4f8:1:2::/64", gateway: "2a01:4f8:9:9::1", routed: true)
    end
    id = VMSpec.seed_ipv6(cidr: "2a01:4f8:1:2::/64", gateway: "2a01:4f8:1:2::2", routed: true)
    V6Pool.find_subnet?(id).not_nil!.routed.should be_true
  end

  it "refuses bad blocks, gateways and DNS servers" do
    VMSpec.setup
    expect_raises(Hotdish::VMs::ValidationError, /IPv6 block like/) { VMSpec.seed_ipv6(cidr: "10.0.0.0/24") }
    expect_raises(Hotdish::VMs::ValidationError, /largest block/) { VMSpec.seed_ipv6(cidr: "2001:db8::/16") }
    expect_raises(Hotdish::VMs::ValidationError, /too small/) { VMSpec.seed_ipv6(cidr: "2001:db8::/127") }
    expect_raises(Hotdish::VMs::ValidationError, /link-local/) { VMSpec.seed_ipv6(cidr: "fe80::/64") }
    expect_raises(Hotdish::VMs::ValidationError, /gateway/) { VMSpec.seed_ipv6(gateway: "10.0.0.1") }
    expect_raises(Hotdish::VMs::ValidationError, /IPv4 DNS server/) do
      V6Pool.add_ipv6_block(1_i64, "2001:db8:9::/64", "fe80::1", ["1.1.1.1"], false, VMSpec.actor)
    end
    expect_raises(Hotdish::VMs::ValidationError, /at least one IPv6 DNS/) do
      V6Pool.add_ipv6_block(1_i64, "2001:db8:9::/64", "fe80::1", [] of String, false, VMSpec.actor)
    end
  end

  it "refuses overlapping blocks on the same host" do
    VMSpec.setup
    Hotdish.db.writer.exec("INSERT INTO hosts (id, name, kind) VALUES (2, 'pv2', 'remote')")
    VMSpec.seed_ipv6(cidr: "2001:db8:5::/48")
    expect_raises(Hotdish::VMs::ValidationError, /overlaps/) { VMSpec.seed_ipv6(cidr: "2001:db8:5:6::/64") }
    VMSpec.seed_ipv6(host_id: 2_i64, cidr: "2001:db8:5:6::/64")
  end

  it "hands out random addresses from a big block and skips the gateway and exclusions" do
    VMSpec.setup
    id = V6Pool.add_ipv6_block(1_i64, "2001:db8:5:6::/64", "2001:db8:5:6::1", ["2606:4700:4700::1111"], false, VMSpec.actor, nil, ["2001:db8:5:6::2"])
    block = V6::Cidr.parse("2001:db8:5:6::/64")
    picked = (1..20).map do |index|
      address = V6Pool.reserve_ipv6(1_i64, v6_vm("vm#{index}"))
      address.subnet_id.should eq(id)
      address.prefix.should eq(64)
      address.ipv6?.should be_true
      block.contains?(address.address).should be_true
      (V6.parse(address.address) - block.network).should be >= 0x100_u128
      address.address
    end
    picked.uniq.size.should eq(20)
  end

  it "counts up from the bottom of a small block" do
    VMSpec.setup
    V6Pool.add_ipv6_block(1_i64, "2001:db8::/124", "2001:db8::1", ["2606:4700:4700::1111"], false, VMSpec.actor, nil, ["2001:db8::3"])
    first = V6Pool.reserve_ipv6(1_i64, v6_vm("a"))
    second = V6Pool.reserve_ipv6(1_i64, v6_vm("b"))
    [first.address, second.address].should eq(["2001:db8::2", "2001:db8::4"])
  end

  it "gives a routed address a /128" do
    VMSpec.setup
    VMSpec.seed_ipv6(cidr: "2a01:4f8:1:2::/64", gateway: "2a01:4f8:1:2::2", routed: true)
    address = V6Pool.reserve_ipv6(1_i64, v6_vm("a"), "2a01:4f8:1:2::77")
    address.prefix.should eq(128)
    address.routed.should be_true
    address.to_spec.routed.should be_true
    address.gateway.should eq("2a01:4f8:1:2::2")
  end

  it "takes a specific address and refuses taken, gateway, excluded and outside ones" do
    VMSpec.setup
    V6Pool.add_ipv6_block(1_i64, "2001:db8:5:6::/64", "2001:db8:5:6::1", ["2606:4700:4700::1111"], false, VMSpec.actor, nil, ["2001:db8:5:6::9"])
    V6Pool.reserve_ipv6(1_i64, v6_vm("a"), "2001:db8:5:6:0::50").address.should eq("2001:db8:5:6::50")
    expect_raises(Hotdish::VMs::ValidationError, /in use/) { V6Pool.reserve_ipv6(1_i64, v6_vm("b"), "2001:db8:5:6::50") }
    expect_raises(Hotdish::VMs::ValidationError, /gateway/) { V6Pool.reserve_ipv6(1_i64, v6_vm("c"), "2001:db8:5:6::1") }
    expect_raises(Hotdish::VMs::ValidationError, /excluded/) { V6Pool.reserve_ipv6(1_i64, v6_vm("d"), "2001:db8:5:6::9") }
    expect_raises(Hotdish::VMs::ValidationError, /in any IPv6 block/) { V6Pool.reserve_ipv6(1_i64, v6_vm("e"), "2001:db8:9::1") }
    expect_raises(Hotdish::VMs::ValidationError, /first address/) { V6Pool.reserve_ipv6(1_i64, v6_vm("f"), "2001:db8:5:6::") }
  end

  it "says so when a host has no IPv6 block, or none on the VM's VLAN" do
    VMSpec.setup
    expect_raises(Hotdish::VMs::PoolEmptyError, /no IPv6 block/) { V6Pool.reserve_ipv6(1_i64, v6_vm("a")) }
    VMSpec.seed_ipv6(vlan: 40)
    expect_raises(Hotdish::VMs::PoolEmptyError, /no IPv6 block on no VLAN/) { V6Pool.reserve_ipv6(1_i64, v6_vm("b"), nil, V6Pool::VlanMatch.only(nil)) }
    V6Pool.reserve_ipv6(1_i64, v6_vm("c"), nil, V6Pool::VlanMatch.only(40)).vlan.should eq(40)
  end

  it "forgets released IPv6 addresses so the block stays small" do
    VMSpec.setup
    id = VMSpec.seed_ipv6
    vm_id = v6_vm("a")
    V6Pool.reserve_ipv6(1_i64, vm_id)
    V6Pool.addresses(id).size.should eq(1)
    V6Pool.release(vm_id)
    V6Pool.addresses(id).should be_empty
    expect_raises(Hotdish::VMs::Error, /in use/) do
      V6Pool.reserve_ipv6(1_i64, v6_vm("b"))
      V6Pool.remove_subnet(id, VMSpec.actor)
    end
  end

  it "keeps IPv6 out of the IPv4 picks and the free count" do
    VMSpec.setup
    VMSpec.seed_pool
    VMSpec.seed_ipv6
    V6Pool.free_count(1_i64).should eq(13)
    vm_id = v6_vm("a")
    V6Pool.reserve(1_i64, vm_id).address.should eq("10.0.0.2")
    expect_raises(Hotdish::VMs::ValidationError, /IPv6 address/) { V6Pool.reserve(1_i64, vm_id, "2001:db8:5:6::5") }
  end
end

describe "IPv6 netplan" do
  it "writes both families with their own gateways and DNS" do
    VMSpec.setup
    VMSpec.seed_pool
    VMSpec.seed_ipv6
    vm_id = v6_vm("a")
    V6Pool.reserve(1_i64, vm_id)
    V6Pool.reserve_ipv6(1_i64, vm_id, "2001:db8:5:6::a1")
    yaml = Hotdish::VMs::Netplan.render_for("52:54:00:aa:bb:cc", V6Pool.addresses_for(vm_id))
    eth0 = YAML.parse(yaml)["network"]["ethernets"]["eth0"]
    eth0["addresses"].as_a.map(&.as_s).should eq(["10.0.0.2/28", "2001:db8:5:6::a1/64"])
    eth0["accept-ra"].as_bool.should be_false
    eth0["dhcp6"].as_bool.should be_false
    eth0["routes"].as_a.map { |route| {route["via"].as_s, route["on-link"]?.try(&.as_bool)} }.should eq([{"10.0.0.1", nil}, {"fe80::1", true}])
    eth0["nameservers"]["addresses"].as_a.map(&.as_s).should eq(["1.1.1.1", "9.9.9.9", "2606:4700:4700::1111"])
  end

  it "writes an IPv6-only VM with a routed /128" do
    VMSpec.setup
    VMSpec.seed_ipv6(cidr: "2a01:4f8:1:2::/64", gateway: "2a01:4f8:1:2::2", routed: true)
    vm_id = v6_vm("a")
    V6Pool.reserve_ipv6(1_i64, vm_id, "2a01:4f8:1:2::77", V6Pool::VlanMatch.any, true)
    eth0 = YAML.parse(Hotdish::VMs::Netplan.render_for("52:54:00:aa:bb:cc", V6Pool.addresses_for(vm_id)))["network"]["ethernets"]["eth0"]
    eth0["addresses"].as_a.map(&.as_s).should eq(["2a01:4f8:1:2::77/128"])
    eth0["routes"].as_a.map { |route| route["via"].as_s }.should eq(["2a01:4f8:1:2::2"])
    eth0["routes"].as_a.first["on-link"].as_bool.should be_true
  end

  it "leaves IPv4-only netplan as it was" do
    VMSpec.setup
    VMSpec.seed_pool
    vm_id = v6_vm("a")
    V6Pool.reserve(1_i64, vm_id)
    yaml = Hotdish::VMs::Netplan.render_for("52:54:00:aa:bb:cc", V6Pool.addresses_for(vm_id))
    yaml.should_not contain("accept-ra")
    yaml.should_not contain("dhcp6")
  end
end

describe "VMs with IPv6" do
  it "gives a new VM an IPv6 address next to its IPv4 when the host has a block" do
    host = VMSpec.setup
    VMSpec.seed_pool
    VMSpec.seed_ipv6
    vm, _ = Hotdish::VMs::Service.create(VMSpec.params("web01"), VMSpec.actor)
    VMSpec.wait_idle
    spec = host.provisioned.first
    spec.network.address.should eq("10.0.0.2")
    extra = spec.network.ipv6.not_nil!
    V6::Cidr.parse("2001:db8:5:6::/64").contains?(extra.address).should be_true
    extra.prefix.should eq(64)
    extra.gateway.should eq("fe80::1")
    final = Hotdish::VMs::Repo.find!(vm.id)
    final.ip_address.should eq("10.0.0.2")
    final.ipv6_address.should eq(extra.address)
    V6Pool.ipv6_for(vm.id).not_nil!.state.should eq("used")
    host.routed.should be_empty
  end

  it "gives only IPv4 when the host has no IPv6 block" do
    host = VMSpec.setup
    VMSpec.seed_pool
    vm, _ = Hotdish::VMs::Service.create(VMSpec.params("web01"), VMSpec.actor)
    VMSpec.wait_idle
    host.provisioned.first.network.ipv6.should be_nil
    Hotdish::VMs::Repo.find!(vm.id).ipv6_address.should be_nil
  end

  it "skips IPv6 when asked for IPv4 only" do
    host = VMSpec.setup
    VMSpec.seed_pool
    VMSpec.seed_ipv6
    Hotdish::VMs::Service.create(VMSpec.params("web01", ip_version: "ipv4"), VMSpec.actor)
    VMSpec.wait_idle
    host.provisioned.first.network.ipv6.should be_nil
  end

  it "creates an IPv6-only VM without touching the IPv4 pool" do
    host = VMSpec.setup
    VMSpec.seed_pool
    VMSpec.seed_ipv6(cidr: "2a01:4f8:1:2::/64", gateway: "2a01:4f8:1:2::2", routed: true)
    vm, _ = Hotdish::VMs::Service.create(VMSpec.params("web01", ip_version: "ipv6"), VMSpec.actor)
    VMSpec.wait_idle
    network = host.provisioned.first.network
    network.address.should start_with("2a01:4f8:1:2:")
    network.prefix.should eq(128)
    network.routed.should be_true
    network.ipv6.should be_nil
    host.routed.should eq([{"br0", [network.address]}])
    final = Hotdish::VMs::Repo.find!(vm.id)
    final.status.should eq("ready")
    final.ip_address.should be_nil
    final.ipv6_address.should eq(network.address)
    V6Pool.free_count(1_i64).should eq(13)
  end

  it "picks a host with an IPv6 block for an IPv6-only VM" do
    VMSpec.setup(VMSpec::StubHost.new(1_i64, "one"))
    other = VMSpec::StubHost.new(2_i64, "two")
    Hotdish::Hosts.register(other)
    Hotdish.db.writer.exec("INSERT INTO hosts (id, name, kind) VALUES (2, 'two', 'remote')")
    VMSpec.seed_pool(1_i64)
    VMSpec.seed_ipv6(2_i64)
    Hotdish::VMs::Service.create(VMSpec.params("web01", ip_version: "ipv6"), VMSpec.actor)
    VMSpec.wait_idle
    other.provisioned.size.should eq(1)
  end

  it "says plainly when no host has an IPv6 block" do
    VMSpec.setup
    VMSpec.seed_pool
    expect_raises(Hotdish::VMs::PoolEmptyError, /IPv6 block/) { Hotdish::VMs::Service.create(VMSpec.params("web01", ip_version: "ipv6"), VMSpec.actor) }
  end

  it "refuses mixed up requests" do
    VMSpec.setup
    VMSpec.seed_pool
    VMSpec.seed_ipv6
    expect_raises(Hotdish::VMs::ValidationError, /IPv6-only VMs don't get an IPv4 address/) { Hotdish::VMs::Service.create(VMSpec.params("a", ip_version: "ipv6", address: "10.0.0.5"), VMSpec.actor) }
    expect_raises(Hotdish::VMs::ValidationError, /IPv4-only VMs don't get an IPv6 address/) { Hotdish::VMs::Service.create(VMSpec.params("b", ip_version: "ipv4", address6: "2001:db8:5:6::5"), VMSpec.actor) }
    expect_raises(Hotdish::VMs::ValidationError, /isn't an IPv6 address/) { Hotdish::VMs::Service.create(VMSpec.params("c", address6: "10.0.0.5"), VMSpec.actor) }
    expect_raises(Hotdish::VMs::ValidationError, /both, ipv4 or ipv6/) { Hotdish::VMs::Service.create(VMSpec.params("d", ip_version: "ipv5"), VMSpec.actor) }
  end

  it "refuses IPv6 plainly on an old agent and leaves it out of a default create" do
    host = VMSpec.setup
    host.ipv6_ok = false
    VMSpec.seed_pool
    VMSpec.seed_ipv6
    expect_raises(Hotdish::VMs::ValidationError, /update local first, its agent is too old/) do
      Hotdish::VMs::Service.create(VMSpec.params("a", ip_version: "ipv6"), VMSpec.actor)
    end
    _, job_id = Hotdish::VMs::Service.create(VMSpec.params("b"), VMSpec.actor)
    VMSpec.wait_idle
    host.provisioned.first.network.ipv6.should be_nil
    Hotdish::Jobs.find(job_id).not_nil!.log.should contain("too old for IPv6")
  end

  it "locks the filter to every address when adding IPv6 addresses" do
    host = VMSpec.setup
    VMSpec.seed_pool
    vm = ready_vm(host)
    VMSpec.seed_ipv6
    host.apply_switches_address = nil
    job = Hotdish::VMs::Service.add_ip(vm, "2001:db8:5:6::abc", VMSpec.actor)
    host.interfaces["web01"] = [Hotdish::HostTypes::GuestInterface.new("eth0", vm.mac, ["10.0.0.2/28", "2001:db8:5:6::abc/64"])]
    VMSpec.wait_idle
    Hotdish::Jobs.find(job).not_nil!.status.should eq("succeeded")
    host.filters.last[2].should eq(["10.0.0.2", "2001:db8:5:6::abc"])
    host.written[Hotdish::VMs::Netplan::PATH][0].should contain("2001:db8:5:6::abc/64")
    Hotdish::VMs::Repo.find!(vm.id).ipv6_address.should eq("2001:db8:5:6::abc")
    second = Hotdish::VMs::Service.add_ip(Hotdish::VMs::Repo.find!(vm.id), "2001:db8:5:6::abd", VMSpec.actor)
    host.interfaces["web01"] = [Hotdish::HostTypes::GuestInterface.new("eth0", vm.mac, ["10.0.0.2/28", "2001:db8:5:6::abc/64", "2001:db8:5:6::abd/64"])]
    VMSpec.wait_idle
    Hotdish::Jobs.find(second).not_nil!.status.should eq("succeeded")
    host.filters.last[2].should eq(["10.0.0.2", "2001:db8:5:6::abc", "2001:db8:5:6::abd"])
    netplan = host.written[Hotdish::VMs::Netplan::PATH][0]
    netplan.should contain("2001:db8:5:6::abc/64")
    netplan.should contain("2001:db8:5:6::abd/64")
    netplan.scan("to: default").size.should eq(2)
    Hotdish::VMs::Repo.find!(vm.id).ipv6_address.should eq("2001:db8:5:6::abc")
  end

  it "routes a routed address before the guest config changes" do
    host = VMSpec.setup
    VMSpec.seed_pool
    vm = ready_vm(host)
    VMSpec.seed_ipv6(cidr: "2a01:4f8:1:2::/64", gateway: "2a01:4f8:1:2::2", routed: true)
    Hotdish::VMs::Service.add_ip(vm, "2a01:4f8:1:2::77", VMSpec.actor)
    host.interfaces["web01"] = [Hotdish::HostTypes::GuestInterface.new("eth0", vm.mac, ["10.0.0.2/28", "2a01:4f8:1:2::77/128"])]
    VMSpec.wait_idle
    host.calls.index { |call| call.starts_with?("prepare_ipv6 br0 2a01:4f8:1:2::77") }.not_nil!.should be < host.calls.index { |call| call.starts_with?("write_file") }.not_nil!
  end

  it "refuses to add IPv6 on an old agent and adds IPv4 to an IPv6-only VM" do
    host = VMSpec.setup
    VMSpec.seed_pool
    VMSpec.seed_ipv6
    vm = ready_vm(host, "web01", "ipv4")
    host.ipv6_ok = false
    expect_raises(Hotdish::VMs::ValidationError, /its agent is too old/) { Hotdish::VMs::Service.add_ip(vm, nil, VMSpec.actor, 6) }
    host.ipv6_ok = true
    only = ready_vm(host, "web02", "ipv6")
    main6 = Hotdish::VMs::IpPool.address_for(only.id).not_nil!
    job = Hotdish::VMs::Service.add_ip(only, nil, VMSpec.actor)
    host.interfaces["web02"] = [Hotdish::HostTypes::GuestInterface.new("eth0", only.mac, ["#{main6.address}/64", "10.0.0.3/28"])]
    VMSpec.wait_idle
    Hotdish::Jobs.find(job).not_nil!.status.should eq("succeeded")
    held = Hotdish::VMs::IpPool.addresses_for(only.id)
    held.map(&.address).should eq([main6.address, "10.0.0.3"])
    held.first.is_primary.should be_true
    host.filters.last[2].should eq([main6.address, "10.0.0.3"])
    netplan = host.written[Hotdish::VMs::Netplan::PATH][0]
    netplan.should contain("10.0.0.3/28")
    netplan.should contain("via: \"10.0.0.1\"")
    Hotdish::VMs::Repo.find!(only.id).ip_address.should eq("10.0.0.3")
  end

  it "changes the IPv6 address and keeps the IPv4 one as the main address" do
    host = VMSpec.setup
    VMSpec.seed_pool
    VMSpec.seed_ipv6
    vm = ready_vm(host)
    old = Hotdish::VMs::Repo.find!(vm.id).ipv6_address.not_nil!
    Hotdish::VMs::Service.change_ip(vm, "2001:db8:5:6::beef", VMSpec.actor)
    host.interfaces["web01"] = [Hotdish::HostTypes::GuestInterface.new("eth0", vm.mac, ["10.0.0.2/28", "2001:db8:5:6::beef/64"])]
    VMSpec.wait_idle
    final = Hotdish::VMs::Repo.find!(vm.id)
    final.ip_address.should eq("10.0.0.2")
    final.ipv6_address.should eq("2001:db8:5:6::beef")
    V6Pool.address_for(vm.id).not_nil!.address.should eq("10.0.0.2")
    V6Pool.addresses_for(vm.id).map(&.address).should_not contain(old)
  end

  it "removes the IPv6 address of a dual stack VM but not the only address of an IPv6-only VM" do
    host = VMSpec.setup
    VMSpec.seed_pool
    VMSpec.seed_ipv6
    vm = ready_vm(host)
    v6 = Hotdish::VMs::Repo.find!(vm.id).ipv6_address.not_nil!
    Hotdish::VMs::Service.remove_ip(vm, v6.upcase, VMSpec.actor)
    VMSpec.wait_idle
    Hotdish::VMs::Repo.find!(vm.id).ipv6_address.should be_nil
    host.filters.last[2].should eq(["10.0.0.2"])
    only = ready_vm(host, "web02", "ipv6")
    expect_raises(Hotdish::VMs::ValidationError, /main address/) do
      Hotdish::VMs::Service.remove_ip(only, Hotdish::VMs::Repo.find!(only.id).ipv6_address.not_nil!, VMSpec.actor)
    end
  end

  it "keeps the IPv6 address through a reinstall" do
    host = VMSpec.setup
    VMSpec.seed_pool
    VMSpec.seed_ipv6
    vm = ready_vm(host)
    v6 = Hotdish::VMs::Repo.find!(vm.id).ipv6_address.not_nil!
    host.provisioned.clear
    Hotdish::VMs::Service.reinstall(vm, Hotdish::VMs::Service::ReinstallParams.new, "web01", VMSpec.actor)
    VMSpec.wait_idle
    host.provisioned.first.network.ipv6.not_nil!.address.should eq(v6)
  end

  it "describes a VM's network for other features" do
    host = VMSpec.setup
    VMSpec.seed_pool
    VMSpec.seed_ipv6
    vm = ready_vm(host)
    network = Hotdish::VMs::Networking.network_spec_for(vm.id, vm.mac, "br9").not_nil!
    network.bridge.should eq("br9")
    network.address.should eq("10.0.0.2")
    network.ipv6.not_nil!.address.should eq(Hotdish::VMs::Repo.find!(vm.id).ipv6_address)
    network.addresses.size.should eq(2)
  end
end
