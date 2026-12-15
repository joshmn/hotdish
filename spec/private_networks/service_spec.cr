require "./support/all"

alias PNService = Hotdish::PrivateNetworks::Service
alias PNRepo = Hotdish::PrivateNetworks::Repo

describe Hotdish::PrivateNetworks::Service do
  describe "names" do
    it "accepts lowercase names that start with a letter" do
      PrivateNetworkSpec.setup
      ["backend", "a", "web-2", "a" + "b" * 30].each do |name|
        PNService.create(1_i64, name, PrivateNetworkSpec.actor).name.should eq(name)
      end
    end

    it "lowercases and trims what you type" do
      PrivateNetworkSpec.setup
      PNService.create(1_i64, "  Backend ", PrivateNetworkSpec.actor).name.should eq("backend")
    end

    it "refuses everything else" do
      PrivateNetworkSpec.setup
      ["", "1backend", "-x", "back_end", "back end", "a" * 32, "back.end", "bäck"].each do |name|
        expect_raises(Hotdish::PrivateNetworks::ValidationError) { PNService.create(1_i64, name, PrivateNetworkSpec.actor) }
      end
      PNRepo.all.should be_empty
    end

    it "refuses a duplicate on the same host but allows it on another" do
      PrivateNetworkSpec.setup(second_host: true)
      PNService.create(1_i64, "backend", PrivateNetworkSpec.actor)
      error = expect_raises(Hotdish::PrivateNetworks::ValidationError) { PNService.create(1_i64, "backend", PrivateNetworkSpec.actor) }
      error.message.to_s.should contain("pv1 already has a private network called backend")
      PNService.create(2_i64, "backend", PrivateNetworkSpec.actor).host_id.should eq(2_i64)
    end
  end

  describe "create" do
    it "derives the range from the id and creates the libvirt network" do
      host = PrivateNetworkSpec.setup
      first = PNService.create(1_i64, "backend", PrivateNetworkSpec.actor)
      second = PNService.create(1_i64, "data", PrivateNetworkSpec.actor)
      first.cidr.should eq("10.200.#{first.id % 256}.0/24")
      second.cidr.should_not eq(first.cidr)
      host.networks.should contain("hd-priv-#{first.id}")
      host.networks.should contain("hd-priv-#{second.id}")
    end

    it "leaves nothing behind when the host refuses" do
      host = PrivateNetworkSpec.setup
      host.ensure_error = "libvirt said no"
      expect_raises(Hotdish::Host::Error, "libvirt said no") { PNService.create(1_i64, "backend", PrivateNetworkSpec.actor) }
      PNRepo.all.should be_empty
      Hotdish.db.reader.query_one("SELECT result FROM audit_log WHERE action = 'private_network.create'", as: String).should eq("failed")
    end

    it "audits the creation" do
      PrivateNetworkSpec.setup
      PNService.create(1_i64, "backend", PrivateNetworkSpec.actor)
      Hotdish.db.reader.query_one("SELECT target FROM audit_log WHERE action = 'private_network.create'", as: String).should eq("backend")
    end
  end

  describe "join" do
    it "gives the VM a card, an address and a netplan file" do
      host = PrivateNetworkSpec.setup
      host.add_vm("web01")
      vm = PrivateNetworkSpec.vm("web01")
      network = PNService.create(1_i64, "backend", PrivateNetworkSpec.actor)
      job_id = PNService.join(network, vm, PrivateNetworkSpec.actor)
      PrivateNetworkSpec.wait_idle
      Hotdish::Jobs.find(job_id).not_nil!.status.should eq("succeeded")
      Hotdish::Jobs.find(job_id).not_nil!.kind.should eq("private_network.join")

      member = PNRepo.member?(network.id, vm.id).not_nil!
      member.address.should eq("#{network.base}.10")
      member.mac.should match(/\A52:54:00:[0-9a-f]{2}:[0-9a-f]{2}:[0-9a-f]{2}\z/)
      host.nics.should eq([{"web01", network.key, member.mac}])
      host.commands.should contain(["web01", "netplan", "apply"])

      content, mode = host.files["web01:/etc/netplan/60-hotdish-private-#{network.id}.yaml"]
      mode.should eq(0o600)
      content.should contain("hdpriv#{network.id}:")
      content.should contain("macaddress: \"#{member.mac}\"")
      content.should contain("set-name: hdpriv#{network.id}")
      content.should contain("\"#{network.base}.10/24\"")
      content.should_not contain("gateway")
      content.should_not contain("routes")
      content.should_not contain("nameservers")
      YAML.parse(content)["network"]["ethernets"]["hdpriv#{network.id}"]["match"]["macaddress"].as_s.should eq(member.mac)
      Hotdish.db.reader.query_one("SELECT result FROM audit_log WHERE action = 'private_network.join'", as: String).should eq("ok")
    end

    it "hands out distinct addresses and macs" do
      host = PrivateNetworkSpec.setup
      names = ["web01", "web02", "web03"]
      names.each { |name| host.add_vm(name) }
      network = PNService.create(1_i64, "backend", PrivateNetworkSpec.actor)
      names.each { |name| PNService.join(network, PrivateNetworkSpec.vm(name), PrivateNetworkSpec.actor) }
      PrivateNetworkSpec.wait_idle
      members = PNRepo.members(network.id)
      members.map(&.address).sort.should eq(["#{network.base}.10", "#{network.base}.11", "#{network.base}.12"])
      members.map(&.mac).uniq.size.should eq(3)
    end

    it "reuses the lowest free address after someone leaves" do
      host = PrivateNetworkSpec.setup
      ["web01", "web02", "web03"].each { |name| host.add_vm(name) }
      network = PNService.create(1_i64, "backend", PrivateNetworkSpec.actor)
      web01 = PrivateNetworkSpec.vm("web01")
      web02 = PrivateNetworkSpec.vm("web02")
      PNService.join(network, web01, PrivateNetworkSpec.actor)
      PrivateNetworkSpec.wait_idle
      PNService.join(network, web02, PrivateNetworkSpec.actor)
      PrivateNetworkSpec.wait_idle
      PNRepo.member?(network.id, web02.id).not_nil!.address.should eq("#{network.base}.11")

      leave_id = PNService.leave(network, web01, PrivateNetworkSpec.actor)
      PrivateNetworkSpec.wait_idle
      Hotdish::Jobs.find(leave_id).not_nil!.status.should eq("succeeded")
      PNRepo.member?(network.id, web01.id).should be_nil
      host.nic_count("web01").should eq(0)
      host.files.keys.should_not contain("web01:#{network.netplan_path}")

      web03 = PrivateNetworkSpec.vm("web03")
      PNService.join(network, web03, PrivateNetworkSpec.actor)
      PrivateNetworkSpec.wait_idle
      PNRepo.member?(network.id, web03.id).not_nil!.address.should eq("#{network.base}.10")
    end

    it "refuses a VM on another host and says where it is" do
      host = PrivateNetworkSpec.setup(second_host: true)
      host.add_vm("web01")
      vm = PrivateNetworkSpec.vm("web01", 2_i64)
      network = PNService.create(1_i64, "backend", PrivateNetworkSpec.actor)
      error = expect_raises(Hotdish::PrivateNetworks::RefusedError) { PNService.join(network, vm, PrivateNetworkSpec.actor) }
      error.message.should eq("web01 is on pv2, but this network is on pv1. A private network only reaches VMs on the same host. To connect VMs across hosts, use Tailscale")
      PNRepo.members(network.id).should be_empty
      Hotdish::Jobs.recent.should be_empty
    end

    it "refuses a VM that isn't running" do
      host = PrivateNetworkSpec.setup
      host.add_vm("web01", running: false)
      vm = PrivateNetworkSpec.vm("web01")
      network = PNService.create(1_i64, "backend", PrivateNetworkSpec.actor)
      error = expect_raises(Hotdish::PrivateNetworks::RefusedError) { PNService.join(network, vm, PrivateNetworkSpec.actor) }
      error.message.to_s.should start_with("start web01 first")
      host.nics.should be_empty
      Hotdish::Jobs.recent.should be_empty
    end

    it "refuses a VM whose guest agent doesn't answer" do
      host = PrivateNetworkSpec.setup
      host.add_vm("web01")
      host.agent_up = false
      vm = PrivateNetworkSpec.vm("web01")
      network = PNService.create(1_i64, "backend", PrivateNetworkSpec.actor)
      error = expect_raises(Hotdish::PrivateNetworks::RefusedError) { PNService.join(network, vm, PrivateNetworkSpec.actor) }
      error.message.to_s.should contain("guest agent")
      host.nics.should be_empty
    end

    it "refuses a VM that is already a member" do
      host = PrivateNetworkSpec.setup
      host.add_vm("web01")
      vm = PrivateNetworkSpec.vm("web01")
      network = PNService.create(1_i64, "backend", PrivateNetworkSpec.actor)
      PNService.join(network, vm, PrivateNetworkSpec.actor)
      PrivateNetworkSpec.wait_idle
      expect_raises(Hotdish::PrivateNetworks::RefusedError, "already on backend") { PNService.join(network, vm, PrivateNetworkSpec.actor) }
    end

    it "rolls the card back when netplan apply fails" do
      host = PrivateNetworkSpec.setup
      host.add_vm("web01")
      host.netplan_exit = 1
      host.netplan_stderr = "invalid yaml"
      vm = PrivateNetworkSpec.vm("web01")
      network = PNService.create(1_i64, "backend", PrivateNetworkSpec.actor)
      job_id = PNService.join(network, vm, PrivateNetworkSpec.actor)
      PrivateNetworkSpec.wait_idle
      job = Hotdish::Jobs.find(job_id).not_nil!
      job.status.should eq("failed")
      job.error.to_s.should contain("netplan apply failed")
      job.error.to_s.should contain("invalid yaml")
      PNRepo.members(network.id).should be_empty
      host.nics.should be_empty
      host.detached.size.should eq(1)
      host.files.should be_empty
      Hotdish.db.reader.query_one("SELECT result FROM audit_log WHERE action = 'private_network.join'", as: String).should eq("failed")

      host.netplan_exit = 0
      PNService.join(network, vm, PrivateNetworkSpec.actor)
      PrivateNetworkSpec.wait_idle
      PNRepo.member?(network.id, vm.id).not_nil!.address.should eq("#{network.base}.10")
    end

    it "rolls back when the card can't be attached" do
      host = PrivateNetworkSpec.setup
      host.add_vm("web01")
      vm = PrivateNetworkSpec.vm("web01")
      network = PNService.create(1_i64, "backend", PrivateNetworkSpec.actor)
      host.networks.delete(network.key)
      host.ensure_error = "network is gone"
      job_id = PNService.join(network, vm, PrivateNetworkSpec.actor)
      PrivateNetworkSpec.wait_idle
      Hotdish::Jobs.find(job_id).not_nil!.status.should eq("failed")
      PNRepo.members(network.id).should be_empty
      host.files.should be_empty
    end
  end

  describe "a join cut off by a panel restart" do
    it "takes the card it added off again" do
      host = PrivateNetworkSpec.setup
      host.add_vm("web01")
      vm = PrivateNetworkSpec.vm("web01")
      network = PNService.create(1_i64, "backend", PrivateNetworkSpec.actor)
      job_id = PNService.join(network, vm, PrivateNetworkSpec.actor)
      PrivateNetworkSpec.wait_idle
      host.nic_count("web01").should eq(1)
      PNRepo.remove_member(network.id, vm.id)
      PNService.settle_join(vm, Hotdish::Jobs.find(job_id).not_nil!, Hotdish::Jobs::MemoryReporter.new)
      host.nic_count("web01").should eq(0)
    end

    it "leaves the card alone when the join had finished" do
      host = PrivateNetworkSpec.setup
      host.add_vm("web01")
      vm = PrivateNetworkSpec.vm("web01")
      network = PNService.create(1_i64, "backend", PrivateNetworkSpec.actor)
      job_id = PNService.join(network, vm, PrivateNetworkSpec.actor)
      PrivateNetworkSpec.wait_idle
      PNService.settle_join(vm, Hotdish::Jobs.find(job_id).not_nil!, Hotdish::Jobs::MemoryReporter.new)
      host.nic_count("web01").should eq(1)
    end
  end

  describe "leave" do
    it "skips the guest quietly when the VM is off" do
      host = PrivateNetworkSpec.setup
      host.add_vm("web01")
      vm = PrivateNetworkSpec.vm("web01")
      network = PNService.create(1_i64, "backend", PrivateNetworkSpec.actor)
      PNService.join(network, vm, PrivateNetworkSpec.actor)
      PrivateNetworkSpec.wait_idle
      host.stop_vm("web01")
      host.commands.clear
      job_id = PNService.leave(network, vm, PrivateNetworkSpec.actor)
      PrivateNetworkSpec.wait_idle
      Hotdish::Jobs.find(job_id).not_nil!.status.should eq("succeeded")
      host.commands.should be_empty
      host.nic_count("web01").should eq(0)
      PNRepo.members(network.id).should be_empty
    end

    it "refuses a VM that isn't a member" do
      host = PrivateNetworkSpec.setup
      host.add_vm("web01")
      vm = PrivateNetworkSpec.vm("web01")
      network = PNService.create(1_i64, "backend", PrivateNetworkSpec.actor)
      expect_raises(Hotdish::PrivateNetworks::NotFoundError, "web01 isn't on backend") { PNService.leave(network, vm, PrivateNetworkSpec.actor) }
    end
  end

  describe "delete" do
    it "detaches every member and removes the network" do
      host = PrivateNetworkSpec.setup
      names = ["web01", "web02", "web03"]
      names.each { |name| host.add_vm(name) }
      network = PNService.create(1_i64, "backend", PrivateNetworkSpec.actor)
      names.each { |name| PNService.join(network, PrivateNetworkSpec.vm(name), PrivateNetworkSpec.actor) }
      PrivateNetworkSpec.wait_idle
      PNRepo.members(network.id).size.should eq(3)

      job_id = PNService.delete(network, PrivateNetworkSpec.actor)
      PrivateNetworkSpec.wait_idle
      Hotdish::Jobs.find(job_id).not_nil!.status.should eq("succeeded")
      Hotdish::Jobs.find(job_id).not_nil!.kind.should eq("private_network.delete")
      host.nics.should be_empty
      host.detached.map(&.first).sort.should eq(names)
      host.files.should be_empty
      host.networks.should_not contain(network.key)
      PNRepo.find?(network.id).should be_nil
      Hotdish.db.reader.query_one("SELECT COUNT(*) FROM private_network_members", as: Int64).should eq(0)
    end

    it "keeps the network when a VM can't be detached" do
      host = PrivateNetworkSpec.setup
      host.add_vm("web01")
      network = PNService.create(1_i64, "backend", PrivateNetworkSpec.actor)
      vm = PrivateNetworkSpec.vm("web01")
      PNService.join(network, vm, PrivateNetworkSpec.actor)
      PrivateNetworkSpec.wait_idle
      host.detach_error = "libvirt is busy"
      job_id = PNService.delete(network, PrivateNetworkSpec.actor)
      PrivateNetworkSpec.wait_idle
      job = Hotdish::Jobs.find(job_id).not_nil!
      job.status.should eq("failed")
      job.error.to_s.should contain("web01")
      PNRepo.find?(network.id).should_not be_nil
      PNRepo.member?(network.id, vm.id).should_not be_nil
    end

    it "cascades member rows when a VM row is deleted" do
      host = PrivateNetworkSpec.setup
      host.add_vm("web01")
      vm = PrivateNetworkSpec.vm("web01")
      network = PNService.create(1_i64, "backend", PrivateNetworkSpec.actor)
      PNService.join(network, vm, PrivateNetworkSpec.actor)
      PrivateNetworkSpec.wait_idle
      Hotdish.db.writer.exec("DELETE FROM vms WHERE id = ?", vm.id)
      PNRepo.members(network.id).should be_empty
      PNRepo.find?(network.id).should_not be_nil
    end
  end
end
