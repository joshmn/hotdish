require "./support/all"

alias Pool = Hotdish::VMs::IpPool

private def insert_vm(name : String) : Int64
  Hotdish.db.writer.exec(
    "INSERT INTO vms (host_id, name, mac, image_id, vcpus, ram_mb, disk_gb) VALUES (1, ?, ?, 1, 1, 512, 10)",
    name, "52:54:00:#{Random::Secure.hex(1)}:#{Random::Secure.hex(1)}:#{Random::Secure.hex(1)}"
  ).last_insert_id
end

describe Hotdish::VMs::IPv4 do
  it "parses and formats addresses" do
    Hotdish::VMs::IPv4.format(Hotdish::VMs::IPv4.parse("192.168.1.10")).should eq("192.168.1.10")
    Hotdish::VMs::IPv4.parse?("256.1.1.1").should be_nil
    Hotdish::VMs::IPv4.parse?("1.2.3").should be_nil
    Hotdish::VMs::IPv4.parse?("01.2.3.4").should be_nil
    Hotdish::VMs::IPv4.parse?("a.b.c.d").should be_nil
  end

  it "does cidr math" do
    cidr = Hotdish::VMs::IPv4::Cidr.parse("10.1.2.77/24")
    cidr.to_s.should eq("10.1.2.0/24")
    Hotdish::VMs::IPv4.format(cidr.broadcast).should eq("10.1.2.255")
    cidr.contains?("10.1.2.5").should be_true
    cidr.contains?("10.1.3.5").should be_false
    cidr.hosts.size.should eq(254)
    Hotdish::VMs::IPv4::Cidr.parse("10.0.0.0/22").hosts.size.should eq(1022)
    Hotdish::VMs::IPv4::Cidr.parse("0.0.0.0/0").mask.should eq(0_u32)
    expect_raises(Hotdish::VMs::ValidationError) { Hotdish::VMs::IPv4::Cidr.parse("10.0.0.0") }
    expect_raises(Hotdish::VMs::ValidationError) { Hotdish::VMs::IPv4::Cidr.parse("10.0.0.0/33") }
  end
end

describe Hotdish::VMs::IpPool do
  it "creates addresses in order and excludes the gateway and exclusions" do
    id = VMSpec.seed_pool(cidr: "10.0.0.0/28", gateway: "10.0.0.1", excluded: ["10.0.0.2", "10.0.0.14"])
    rows = Pool.addresses(id)
    rows.size.should eq(14)
    rows.map(&.address).first.should eq("10.0.0.1")
    rows.map(&.address).last.should eq("10.0.0.14")
    rows.select { |row| row.state == "excluded" }.map(&.address).should eq(["10.0.0.1", "10.0.0.2", "10.0.0.14"])
    Pool.free_count(1_i64).should eq(11)
    rows.first.prefix.should eq(28)
    rows.first.gateway.should eq("10.0.0.1")
    rows.first.dns.should eq(["1.1.1.1", "9.9.9.9"])
  end

  it "hands out free addresses in position order and skips excluded ones" do
    VMSpec.seed_pool(gateway: "10.0.0.1", excluded: ["10.0.0.2"])
    first = insert_vm("a")
    second = insert_vm("b")
    Pool.reserve(1_i64, first).address.should eq("10.0.0.3")
    Pool.reserve(1_i64, second).address.should eq("10.0.0.4")
  end

  it "reserves a specific address and refuses taken or excluded ones" do
    VMSpec.seed_pool(gateway: "10.0.0.1")
    a = insert_vm("a")
    b = insert_vm("b")
    Pool.reserve(1_i64, a, "10.0.0.9").address.should eq("10.0.0.9")
    expect_raises(Hotdish::VMs::ValidationError, /already in use/) { Pool.reserve(1_i64, b, "10.0.0.9") }
    expect_raises(Hotdish::VMs::ValidationError, /excluded/) { Pool.reserve(1_i64, b, "10.0.0.1") }
    expect_raises(Hotdish::VMs::ValidationError, /in any subnet/) { Pool.reserve(1_i64, b, "172.16.0.5") }
  end

  it "rejects subnets bigger than a /20 and accepts a /22 and a /20" do
    expect_raises(Hotdish::VMs::ValidationError, /too big/) do
      Pool.add_subnet(1_i64, "10.0.0.0/19", "10.0.0.1", ["1.1.1.1"], [] of String, VMSpec.actor)
    end
    id = Pool.add_subnet(1_i64, "10.4.0.0/22", "10.4.0.1", ["1.1.1.1"], [] of String, VMSpec.actor)
    Pool.addresses(id).size.should eq(1022)
    Pool.free_count(1_i64).should eq(1021)
    big = Pool.add_subnet(1_i64, "10.8.0.0/20", "10.8.0.1", ["1.1.1.1"], [] of String, VMSpec.actor)
    Pool.addresses(big).size.should eq(4094)
  end

  it "rejects a gateway outside the subnet and overlapping subnets" do
    expect_raises(Hotdish::VMs::ValidationError, /gateway/) do
      Pool.add_subnet(1_i64, "10.0.0.0/24", "10.0.1.1", ["1.1.1.1"], [] of String, VMSpec.actor)
    end
    VMSpec.seed_pool(cidr: "10.0.0.0/24", gateway: "10.0.0.1")
    expect_raises(Hotdish::VMs::ValidationError, /already in another pool/) do
      Pool.add_subnet(1_i64, "10.0.0.0/25", "10.0.0.1", ["1.1.1.1"], [] of String, VMSpec.actor)
    end
  end

  it "raises PoolEmptyError when nothing is free" do
    VMSpec.seed_pool(cidr: "10.0.0.0/30", gateway: "10.0.0.1")
    vm = insert_vm("a")
    Pool.reserve(1_i64, vm).address.should eq("10.0.0.2")
    expect_raises(Hotdish::VMs::PoolEmptyError) { Pool.reserve(1_i64, insert_vm("b")) }
  end

  it "releases and reuses addresses" do
    VMSpec.seed_pool(cidr: "10.0.0.0/30", gateway: "10.0.0.1")
    vm = insert_vm("a")
    address = Pool.reserve(1_i64, vm)
    Pool.mark_used(address.id)
    Pool.free_count(1_i64).should eq(0)
    Pool.release(vm)
    Pool.free_count(1_i64).should eq(1)
    Pool.reserve(1_i64, insert_vm("b")).address.should eq(address.address)
  end

  it "hands every address out once to 20 competing fibers" do
    VMSpec.seed_pool(cidr: "10.0.0.0/28", gateway: "10.0.0.1", excluded: ["10.0.0.12", "10.0.0.13", "10.0.0.14"])
    Pool.free_count(1_i64).should eq(10)
    vm_ids = (1..20).map { |index| insert_vm("vm#{index}") }
    results = Channel(String | Exception).new(20)
    vm_ids.each do |vm_id|
      spawn do
        begin
          results.send(Pool.reserve(1_i64, vm_id).address)
        rescue error
          results.send(error)
        end
      end
    end
    outcomes = Array(String | Exception).new(20) { results.receive }
    addresses = outcomes.select(String)
    failures = outcomes.select(Exception)
    addresses.size.should eq(10)
    addresses.uniq.size.should eq(10)
    failures.size.should eq(10)
    failures.all?(Hotdish::VMs::PoolEmptyError).should be_true
  end

  it "completes a change only for the owning vm" do
    VMSpec.seed_pool
    owner = insert_vm("a")
    stranger = insert_vm("b")
    old = Pool.reserve(1_i64, owner)
    Pool.mark_used(old.id)
    fresh = Pool.reserve(1_i64, owner)
    Pool.complete_change(old.id, fresh.id, stranger)
    Pool.find_address?(1_i64, old.address).not_nil!.state.should eq("used")
    Pool.find_address?(1_i64, fresh.address).not_nil!.state.should eq("reserved")
    Pool.complete_change(old.id, fresh.id, owner)
    Pool.find_address?(1_i64, old.address).not_nil!.state.should eq("free")
    Pool.address_for(owner).not_nil!.address.should eq(fresh.address)
    Pool.reserved_for(owner).should be_nil
  end

  it "refuses to remove a subnet with addresses in use" do
    id = VMSpec.seed_pool
    vm = insert_vm("a")
    Pool.reserve(1_i64, vm)
    expect_raises(Hotdish::VMs::Error, /in use/) { Pool.remove_subnet(id, VMSpec.actor) }
    Pool.release(vm)
    Pool.remove_subnet(id, VMSpec.actor)
    Pool.subnets.should be_empty
  end
end
