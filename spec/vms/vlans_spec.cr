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

private def cleanup_jobs : Array(Hotdish::Jobs::Job)
  Hotdish::Jobs.recent(50).select { |job| job.kind == "vlan.cleanup" }
end

private def second_host : Nil
  Hotdish.db.writer.exec("INSERT INTO hosts (id, name, kind, status) VALUES (2, 'pv2', 'remote', 'online')")
end

describe Hotdish::VMs::Vlans do
  describe "cleanup" do
    it "remembers a vlan it set up for a vm" do
      VMSpec.setup
      seed_vlan_pool
      Hotdish::VMs::Service.create(VMSpec.params("web01"), VMSpec.actor)
      VMSpec.wait_idle
      Hotdish::VMs::Vlans.set_up(1_i64).should eq([120])
      Hotdish::VMs::Vlans.unused(1_i64).should be_empty
    end

    it "keeps the vlan while its pool is there and drops it once the pool goes" do
      host = VMSpec.setup
      subnet_id = seed_vlan_pool
      vm, _ = Hotdish::VMs::Service.create(VMSpec.params("web01", protect: false), VMSpec.actor)
      VMSpec.wait_idle
      Hotdish::VMs::Service.delete(Hotdish::VMs::Repo.find!(vm.id), "web01", VMSpec.actor)
      VMSpec.wait_idle
      Hotdish::VMs::Repo.find?(vm.id).should be_nil
      host.removed_vlans.should be_empty
      cleanup_jobs.should be_empty
      Hotdish::VMs::Vlans.set_up(1_i64).should eq([120])

      Hotdish::VMs::IpPool.remove_subnet(subnet_id, VMSpec.actor)
      VMSpec.wait_idle
      host.removed_vlans.should eq([120])
      Hotdish::VMs::Vlans.set_up(1_i64).should be_empty
      job = cleanup_jobs.first
      job.status.should eq("succeeded")
      job.host_id.should eq(1_i64)
      job.actor.should eq("josh")
      job.log.should contain("vlan 120 is gone from local")
    end

    it "drops the vlan when the last pasted address of its pool is removed" do
      host = VMSpec.setup
      subnet_id = Hotdish::VMs::IpPool.add_addresses(1_i64, "10.0.2.5", "10.0.2.1", ["1.1.1.1"], {} of String => String, VMSpec.actor, 42)
      Hotdish::VMs::Vlans.remember(1_i64, 42)
      address = Hotdish::VMs::IpPool.addresses(subnet_id).first
      Hotdish::VMs::IpPool.remove_address(address.id, VMSpec.actor)
      VMSpec.wait_idle
      host.removed_vlans.should eq([42])
      Hotdish::VMs::Vlans.set_up(1_i64).should be_empty
    end

    it "only removes vlans nothing on the host needs" do
      host = VMSpec.setup
      seed_vlan_pool
      second_host
      Hotdish::VMs::IpPool.add_subnet(2_i64, "10.0.3.0/29", "10.0.3.1", ["1.1.1.1"], [] of String, VMSpec.actor, 130)
      Hotdish::VMs::Vlans.remember(1_i64, 120)
      Hotdish::VMs::Vlans.remember(1_i64, 130)
      Hotdish::VMs::Vlans.remember(2_i64, 130)
      Hotdish::VMs::Vlans.needed(1_i64).should eq(Set{120})
      Hotdish::VMs::Vlans.unused(1_i64).should eq([130])
      Hotdish::VMs::Vlans.unused(2_i64).should be_empty
      Hotdish::VMs::Vlans.cleanup_unused(2_i64).should be_nil
      job_id = Hotdish::VMs::Vlans.cleanup_unused(1_i64).not_nil!
      VMSpec.wait_idle
      job = Hotdish::Jobs.find(job_id).not_nil!
      job.status.should eq("succeeded")
      job.actor.should eq("system")
      host.removed_vlans.should eq([130])
      Hotdish::VMs::Vlans.set_up(1_i64).should eq([120])
      Hotdish::VMs::Vlans.set_up(2_i64).should eq([130])
    end

    it "keeps a vlan that a vm on the host still has an address on" do
      VMSpec.setup
      second_host
      Hotdish::VMs::IpPool.add_subnet(2_i64, "10.0.3.0/29", "10.0.3.1", ["1.1.1.1"], [] of String, VMSpec.actor, 130)
      image_id = Hotdish.db.reader.query_one("SELECT id FROM images ORDER BY id LIMIT 1", as: Int64)
      vm_id = Hotdish.db.writer.exec("INSERT INTO vms (host_id, name, mac, image_id, vcpus, ram_mb, disk_gb, status) VALUES (1, 'web09', '52:54:00:00:00:09', ?, 1, 512, 5, 'ready')", image_id).last_insert_id
      Hotdish::VMs::IpPool.reserve(2_i64, vm_id)
      Hotdish::VMs::Vlans.remember(1_i64, 130)
      Hotdish::VMs::Vlans.needed(1_i64).should eq(Set{130})
      Hotdish::VMs::Vlans.cleanup_unused(1_i64).should be_nil
    end

    it "keeps the row and fails the job when the host won't let go, without failing the removal" do
      host = VMSpec.setup
      host.vlan_remove_error = "hdbr120 still has vnet0 plugged into it, so vlan 120 stays. move or delete those vms first"
      subnet_id = seed_vlan_pool
      Hotdish::VMs::Vlans.remember(1_i64, 120)
      Hotdish::VMs::IpPool.remove_subnet(subnet_id, VMSpec.actor)
      VMSpec.wait_idle
      Hotdish::VMs::IpPool.find_subnet?(subnet_id).should be_nil
      job = cleanup_jobs.first
      job.status.should eq("failed")
      job.error.to_s.should contain("couldn't remove vlan 120 from local")
      job.log.should contain("hdbr120 still has vnet0 plugged into it")
      Hotdish::VMs::Vlans.set_up(1_i64).should eq([120])

      host.vlan_remove_error = nil
      Hotdish::VMs::Vlans.cleanup_unused(1_i64).should_not be_nil
      VMSpec.wait_idle
      host.removed_vlans.should eq([120])
      Hotdish::VMs::Vlans.set_up(1_i64).should be_empty
    end

    it "doesn't queue anything when no vlan was ever set up" do
      VMSpec.setup
      subnet_id = seed_vlan_pool
      Hotdish::VMs::IpPool.remove_subnet(subnet_id, VMSpec.actor)
      VMSpec.wait_idle
      cleanup_jobs.should be_empty
    end

    it "fails the job and keeps the row when the host isn't connected" do
      VMSpec.setup
      second_host
      Hotdish::VMs::Vlans.remember(2_i64, 77)
      job_id = Hotdish::VMs::Vlans.cleanup_unused(2_i64).not_nil!
      VMSpec.wait_idle
      Hotdish::Jobs.find(job_id).not_nil!.status.should eq("failed")
      Hotdish::VMs::Vlans.set_up(2_i64).should eq([77])
    end

    it "forgets a host's vlans when the host is deleted" do
      VMSpec.setup
      second_host
      Hotdish::VMs::Vlans.remember(2_i64, 77)
      Hotdish.db.writer.exec("DELETE FROM hosts WHERE id = 2")
      Hotdish::VMs::Vlans.set_up(2_i64).should be_empty
    end
  end
end
