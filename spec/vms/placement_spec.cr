require "./support/all"

private def stub(id : Int64, name : String, total_mb : Int64, allocated_mb : Int64 = 0_i64, cpus : Int32 = 8) : VMSpec::StubHost
  VMSpec::StubHost.new(id, name, total_mb, allocated_mb, cpus)
end

private def three_hosts : Array(Hotdish::Host)
  hosts = [stub(1_i64, "local", 8192_i64, 6000_i64), stub(2_i64, "pv2", 65536_i64, 1000_i64), stub(3_i64, "pv3", 65536_i64, 1000_i64)]
  Hotdish.db.writer.exec("INSERT INTO hosts (id, name, kind) VALUES (2, 'pv2', 'remote'), (3, 'pv3', 'remote')")
  VMSpec.setup(hosts.first)
  hosts[1..].each { |host| Hotdish::Hosts.register(host) }
  hosts.each { |host| VMSpec.seed_pool(host.id, "10.0.#{host.id}.0/28", "10.0.#{host.id}.1") }
  hosts.map(&.as(Hotdish::Host))
end

private def old_pick(hosts : Array(Hotdish::Host), params : Hotdish::VMs::Service::CreateParams) : Hotdish::Host?
  candidates = hosts.map do |host|
    cap = host.capacity
    free = Hotdish::VMs::Capacity.free_ram_mb(cap) - Hotdish::VMs::Capacity.pending(host.id).ram_mb
    {host, free, Hotdish::VMs::Capacity.evaluate(cap, params.vcpus, params.ram_mb, params.disk_gb, 0_i64, host.id)}
  end
  fitting = candidates.select(&.[2].empty?)
  return if fitting.empty?
  best = fitting.first
  fitting.each { |candidate| best = candidate if candidate[1] > best[1] }
  best[0]
end

private def sample(host : Hotdish::Host, at : Int64 = Time.utc.to_unix) : {Hotdish::HostTypes::Capacity, Int64}
  {host.capacity, at}
end

describe "Hotdish::VMs::Placement.select!" do
  it "selects only from the supplied hosts even when another host is registered" do
    hosts = three_hosts
    available = [hosts[2]]
    requirements = VMSpec.params("web01", ram_mb: 4096_i64).placement_requirements
    Hotdish::VMs::Placement.select!(available, requirements).id.should eq(3_i64)
    expect_raises(Hotdish::VMs::ValidationError, "host 2 isn't connected") do
      Hotdish::VMs::Placement.select!(available, requirements.copy_with(host_id: 2_i64))
    end
  end
end

describe "Hotdish::VMs::Placement.rank" do
  it "picks the same host the old select_host loop did, ties going to the lower id" do
    hosts = three_hosts
    [{1, 1024_i64}, {2, 2048_i64}, {2, 4096_i64}, {4, 8192_i64}, {4, 60000_i64}, {16, 4096_i64}, {1, 70000_i64}].each do |(vcpus, ram)|
      params = VMSpec.params("web01", vcpus: vcpus, ram_mb: ram)
      ranked = Hotdish::VMs::Placement.rank(hosts, params.placement_requirements)
      ranked.size.should eq(3)
      chosen = ranked.first.fits? ? ranked.first.host : nil
      chosen.try(&.id).should eq(old_pick(hosts, params).try(&.id))
    end
  end

  it "lists fitting hosts first by free RAM and keeps the rest in the order given" do
    hosts = three_hosts
    hosts[2].as(VMSpec::StubHost).capacity_value = stub(3_i64, "pv3", 65536_i64, 30000_i64).capacity_value
    ranked = Hotdish::VMs::Placement.rank(hosts, VMSpec.params("web01", ram_mb: 4096_i64).placement_requirements)
    ranked.map(&.host.id).should eq([2_i64, 3_i64, 1_i64])
    ranked.map(&.fits?).should eq([true, true, false])
    ranked.last.reasons.first.should contain("RAM")
    full = Hotdish::VMs::Placement.rank(hosts, VMSpec.params("web01", ram_mb: 200_000_i64).placement_requirements)
    full.map(&.host.id).should eq([1_i64, 2_i64, 3_i64])
    full.none?(&.fits?).should be_true
  end

  it "reads capacity from the source it is given instead of the host" do
    hosts = three_hosts
    roomy = stub(9_i64, "cache", 131072_i64).capacity_value
    source = ->(host : Hotdish::Host) { host.id == 1_i64 ? roomy : nil.as(Hotdish::HostTypes::Capacity?) }
    ranked = Hotdish::VMs::Placement.rank(hosts, VMSpec.params("web01", ram_mb: 4096_i64).placement_requirements, source)
    ranked.map(&.host.id).should eq([1_i64])
    ranked.first.fits?.should be_true
  end

  it "still raises the same errors from create" do
    hosts = three_hosts
    hosts.each { |host| host.as(VMSpec::StubHost).capacity_value = stub(host.id, host.name, 4096_i64, 4000_i64).capacity_value }
    error = expect_raises(Hotdish::VMs::CapacityError) { Hotdish::VMs::Service.create(VMSpec.params("web01", ram_mb: 2048_i64), VMSpec.actor) }
    error.reasons.size.should eq(3)
    error.reasons.map(&.split(":").first).should eq(["local", "pv2", "pv3"])
  end
end

describe "Hotdish::VMs::Placement.preview" do
  it "gives every host a state and names the pick" do
    hosts = three_hosts
    sampled = ->(id : Int64) { hosts.find { |host| host.id == id }.try { |host| sample(host).as({Hotdish::HostTypes::Capacity, Int64}?) } }
    placements, pick = Hotdish::VMs::Placement.preview(hosts, VMSpec.params("web01", ram_mb: 4096_i64).placement_requirements, sampled)
    placements.map(&.state).should eq(["ok", "ok", "ok"])
    placements.map(&.fits?).should eq([false, true, true])
    pick.should eq(2_i64)
  end

  it "marks offline, closed, pinned and addressless hosts and hosts with no sample" do
    hosts = three_hosts
    hosts[0].as(VMSpec::StubHost).is_online = false
    Hotdish::VMs::Intake.set(2_i64, false, VMSpec.actor)
    placements, pick = Hotdish::VMs::Placement.preview(hosts, VMSpec.params("web01").placement_requirements, ->(_id : Int64) { nil.as({Hotdish::HostTypes::Capacity, Int64}?) })
    placements.map(&.state).should eq(["offline", "closed", "no_sample"])
    pick.should be_nil
    Hotdish::VMs::Intake.set(2_i64, true, VMSpec.actor)
    hosts[0].as(VMSpec::StubHost).is_online = true
    sampled = ->(id : Int64) { hosts.find { |host| host.id == id }.try { |host| sample(host).as({Hotdish::HostTypes::Capacity, Int64}?) } }
    pinned, pick = Hotdish::VMs::Placement.preview(hosts, VMSpec.params("web01").placement_requirements, sampled, 3_i64)
    pinned.map(&.state).should eq(["pinned", "pinned", "ok"])
    pick.should eq(3_i64)
    wanted, _ = Hotdish::VMs::Placement.preview(hosts, VMSpec.params("web01", address: "10.0.3.5").placement_requirements, sampled)
    wanted.map(&.state).should eq(["no_address", "no_address", "ok"])
  end

  it "does not pick a host that has no sample even when it would fit" do
    hosts = three_hosts
    sampled = ->(id : Int64) { id == 1_i64 ? sample(hosts.first).as({Hotdish::HostTypes::Capacity, Int64}?) : nil.as({Hotdish::HostTypes::Capacity, Int64}?) }
    placements, pick = Hotdish::VMs::Placement.preview(hosts, VMSpec.params("web01", ram_mb: 128_i64).placement_requirements, sampled)
    placements.map(&.state).should eq(["ok", "no_sample", "no_sample"])
    pick.should eq(1_i64)
  end
end
