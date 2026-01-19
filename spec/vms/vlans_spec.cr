require "./support/all"

private def seed_vlan_pool(cidr : String = "10.0.1.0/29", gateway : String = "10.0.1.1", vlan : Int32 = 120) : Int64
  Hotdish::VMs::IpPool.add_subnet(1_i64, cidr, gateway, ["1.1.1.1"], [] of String, VMSpec.actor, vlan)
end

describe Hotdish::VMs::IpPool do
  describe "vlans" do
    it "stores the vlan on a subnet and its addresses" do
      VMSpec.setup
      id = seed_vlan_pool
      Hotdish::VMs::IpPool.find_subnet?(id).not_nil!.vlan.should eq(120)
      Hotdish::VMs::IpPool.addresses(id).map(&.vlan).uniq!.should eq([120])
      Hotdish.db.reader.query_one("SELECT details FROM audit_log WHERE action = 'ip_pool.add_subnet'", as: String).should contain(%("vlan":"120"))
    end

    it "stores the vlan on pasted addresses" do
      VMSpec.setup
      id = Hotdish::VMs::IpPool.add_addresses(1_i64, "203.0.113.10-12", "203.0.113.1", ["1.1.1.1"], {} of String => String, VMSpec.actor, 42)
      Hotdish::VMs::IpPool.find_subnet?(id).not_nil!.vlan.should eq(42)
    end

    it "leaves pools without a vlan untagged" do
      VMSpec.setup
      id = VMSpec.seed_pool
      Hotdish::VMs::IpPool.find_subnet?(id).not_nil!.vlan.should be_nil
    end

    it "refuses vlan ids outside 1 to 4094" do
      VMSpec.setup
      [0, 4095, -3].each do |bad|
        expect_raises(Hotdish::VMs::ValidationError, /1 to 4094/) { seed_vlan_pool(vlan: bad) }
      end
      Hotdish::VMs::IpPool.subnets.should be_empty
    end

    it "parses what people type" do
      Hotdish::VMs::IpPool.parse_vlan(nil).should be_nil
      Hotdish::VMs::IpPool.parse_vlan("  ").should be_nil
      Hotdish::VMs::IpPool.parse_vlan("120").should eq(120)
      Hotdish::VMs::IpPool.parse_vlan(" VLAN 7 ").should eq(7)
      Hotdish::VMs::IpPool.parse_vlan("4094").should eq(4094)
      ["0", "4095", "abc", "12a"].each do |bad|
        expect_raises(Hotdish::VMs::ValidationError) { Hotdish::VMs::IpPool.parse_vlan(bad) }
      end
    end

    it "keeps a strict pick on the same vlan" do
      VMSpec.setup
      VMSpec.seed_pool
      seed_vlan_pool
      picked = ->(match : Hotdish::VMs::IpPool::VlanMatch) do
        row_id = Hotdish.db.transaction { |conn| Hotdish::VMs::IpPool.pick(conn, 1_i64, nil, nil, match)[0] }
        Hotdish.db.reader.query_one("SELECT i.address, s.vlan FROM ips i JOIN subnets s ON s.id = i.subnet_id WHERE i.id = ?", row_id) { |rs| {rs.read(String), rs.read(Int64?)} }
      end
      tagged = picked.call(Hotdish::VMs::IpPool::VlanMatch.only(120))
      tagged[1].should eq(120)
      tagged[0].should start_with("10.0.1.")
      plain = picked.call(Hotdish::VMs::IpPool::VlanMatch.only(nil))
      plain[1].should be_nil
      plain[0].should start_with("10.0.0.")
      picked.call(Hotdish::VMs::IpPool::VlanMatch.any)[0].should start_with("10.0.0.")
    end

    it "refuses a specific address on another vlan" do
      VMSpec.setup
      VMSpec.seed_pool
      seed_vlan_pool
      expect_raises(Hotdish::VMs::ValidationError, /is on VLAN 120 but this VM's network card is on no VLAN/) do
        Hotdish::VMs::IpPool.reserve(1_i64, 1_i64, "10.0.1.3", false, nil, Hotdish::VMs::IpPool::VlanMatch.only(nil))
      end
    end

    it "says when a vlan pool is empty" do
      VMSpec.setup
      VMSpec.seed_pool
      expect_raises(Hotdish::VMs::PoolEmptyError, /VLAN 120/) do
        Hotdish::VMs::IpPool.reserve(1_i64, 1_i64, nil, false, nil, Hotdish::VMs::IpPool::VlanMatch.only(120))
      end
    end
  end
end

describe Hotdish::VMs::Service do
  describe "vlans" do
    it "puts a vm with a vlan address on the vlan bridge" do
      host = VMSpec.setup
      seed_vlan_pool
      vm, job_id = Hotdish::VMs::Service.create(VMSpec.params("web01"), VMSpec.actor)
      VMSpec.wait_idle
      Hotdish::Jobs.find(job_id).not_nil!.status.should eq("succeeded")
      host.vlans.should eq([{"br0", 120}])
      host.provisioned.first.network.bridge.should eq("hdbr120")
      Hotdish::VMs::Repo.find!(vm.id).status.should eq("ready")
      Hotdish::Jobs.find(job_id).not_nil!.log.should contain("vlan 120 goes through bridge hdbr120")
    end

    it "leaves an untagged vm on the host bridge" do
      host = VMSpec.setup
      VMSpec.seed_pool
      Hotdish::VMs::Service.create(VMSpec.params("web01"), VMSpec.actor)
      VMSpec.wait_idle
      host.vlans.should be_empty
      host.provisioned.first.network.bridge.should eq("br0")
    end

    it "fails the create when the host can't set up the vlan" do
      host = VMSpec.setup
      host.vlan_error = "pv1 can't put VMs on a VLAN yet, update the agent on pv1 first"
      seed_vlan_pool
      vm, job_id = Hotdish::VMs::Service.create(VMSpec.params("web01"), VMSpec.actor)
      VMSpec.wait_idle
      job = Hotdish::Jobs.find(job_id).not_nil!
      job.status.should eq("failed")
      job.error.to_s.should contain("update the agent")
      host.provisioned.should be_empty
      Hotdish::VMs::Repo.find!(vm.id).status.should eq("failed")
    end

    it "keeps an extra address on the vm's vlan" do
      host = VMSpec.setup
      host.exec_timeout_on_netplan = false
      VMSpec.seed_pool
      seed_vlan_pool
      vm, _ = Hotdish::VMs::Service.create(VMSpec.params("web01", address: "10.0.1.2"), VMSpec.actor)
      VMSpec.wait_idle
      vm = Hotdish::VMs::Repo.find!(vm.id)
      expect_raises(Hotdish::VMs::ValidationError, /same VLAN/) { Hotdish::VMs::Service.add_ip(vm, "10.0.0.5", VMSpec.actor) }
      expect_raises(Hotdish::VMs::ValidationError, /same VLAN/) { Hotdish::VMs::Service.change_ip(vm, "10.0.0.5", VMSpec.actor) }
      Hotdish::VMs::IpPool.reserved_for(vm.id).should be_nil
    end
  end

  describe "private networks at create" do
    it "joins the picked networks once the vm is ready" do
      host = VMSpec.setup
      host.exec_timeout_on_netplan = false
      VMSpec.seed_pool
      network = Hotdish::PrivateNetworks::Service.create(1_i64, "backend", VMSpec.actor)
      vm, job_id = Hotdish::VMs::Service.create(VMSpec.params("web01").copy_with(private_network_ids: [network.id]), VMSpec.actor)
      VMSpec.wait_idle
      Hotdish::Jobs.find(job_id).not_nil!.log.should contain("to add web01 to the private network backend")
      member = Hotdish::PrivateNetworks::Repo.member?(network.id, vm.id).not_nil!
      host.private_nics.should eq([{"web01", network.key, member.mac}])
      Hotdish::Jobs.recent(10, vm.id).map(&.kind).should contain("private_network.join")
    end

    it "picks the host of the network when none is given" do
      VMSpec.setup
      VMSpec.seed_pool
      network = Hotdish::PrivateNetworks::Service.create(1_i64, "backend", VMSpec.actor)
      vm, _ = Hotdish::VMs::Service.create(VMSpec.params("web01").copy_with(private_network_ids: [network.id]), VMSpec.actor)
      vm.host_id.should eq(1_i64)
      VMSpec.wait_idle
    end

    it "refuses a network on another host" do
      VMSpec.setup
      VMSpec.seed_pool
      Hotdish.db.writer.exec("INSERT INTO hosts (id, name, kind, status) VALUES (2, 'pv2', 'remote', 'online')")
      other = Hotdish::PrivateNetworks::Repo.insert(2_i64, "elsewhere")
      expect_raises(Hotdish::VMs::ValidationError, /on a different host/) do
        Hotdish::VMs::Service.create(VMSpec.params("web01", host_id: 1_i64).copy_with(private_network_ids: [other.id]), VMSpec.actor)
      end
      Hotdish::VMs::Repo.find_by_name?("web01").should be_nil
    end

    it "refuses networks on different hosts" do
      VMSpec.setup
      VMSpec.seed_pool
      Hotdish.db.writer.exec("INSERT INTO hosts (id, name, kind, status) VALUES (2, 'pv2', 'remote', 'online')")
      here = Hotdish::PrivateNetworks::Repo.insert(1_i64, "here")
      there = Hotdish::PrivateNetworks::Repo.insert(2_i64, "there")
      expect_raises(Hotdish::VMs::ValidationError, /different hosts/) do
        Hotdish::VMs::Service.create(VMSpec.params("web01").copy_with(private_network_ids: [here.id, there.id]), VMSpec.actor)
      end
    end

    it "refuses a network that doesn't exist" do
      VMSpec.setup
      VMSpec.seed_pool
      expect_raises(Hotdish::VMs::ValidationError, /doesn't exist/) do
        Hotdish::VMs::Service.create(VMSpec.params("web01").copy_with(private_network_ids: [999_i64]), VMSpec.actor)
      end
    end
  end
end
