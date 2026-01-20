require "./rigs"

describe "firewalls on remote hosts" do
  it "sends the rules to the agent and back to its host" do
    rig = LoopRig.new
    rig.start
    rig.settle
    rules = [Hotdish::HostTypes::FirewallRule.new("tcp", 8000, 8100, "203.0.113.0/24"), Hotdish::HostTypes::FirewallRule.new("icmp")]
    rig.remote.set_firewall("web01", "52:54:00:00:00:01", ["10.0.0.2"], rules)
    rig.remote.set_firewall("web01", "52:54:00:00:00:01", ["10.0.0.2"], nil)
    calls = rig.agent.host.firewall_calls
    calls.size.should eq(2)
    calls[0][3].should eq(rules)
    calls[1][3].should be_nil
  end

  it "tells the user to update an agent that doesn't know about firewalls" do
    rig = LoopRig.new
    rig.start
    rig.settle
    rig.agent.host.firewall_known = false
    expect_raises(Hotdish::Host::Error, "update rack first, its agent is too old to apply firewalls") do
      rig.remote.set_firewall("web01", "52:54:00:00:00:01", ["10.0.0.2"], [] of Hotdish::HostTypes::FirewallRule)
    end
  end

  it "passes other agent errors through" do
    rig = LoopRig.new
    rig.start
    rig.settle
    expect_raises(Hotdish::Host::Error, /bridge filtering is off/) do
      rig.remote.set_firewall("nofilter", "52:54:00:00:00:01", ["10.0.0.2"], [] of Hotdish::HostTypes::FirewallRule)
    end
  end

  it "has a timeout and stores the command for replay safety" do
    Hotdish::Remote::Protocol.timeout("set_firewall").should eq(1.minute)
    Hotdish::Remote::Protocol.idempotent_store?("set_firewall").should be_true
  end

  it "reads provision specs from old panels without firewall rules" do
    spec = Hotdish::HostTypes::ProvisionSpec.from_json(%({"name":"db01","vcpus":1,"ram_mb":512,"disk_gb":5,"image":{"name":"i","path":"/p","osinfo":"o","family":"ubuntu","arch":"amd64","username":"u","guest_agent_package":"qemu-guest-agent"},"network":{"bridge":"br0","mac":"52:54:00:00:00:01","address":"10.0.0.2","prefix":24,"gateway":"10.0.0.1","dns":["1.1.1.1"]},"username":"u","ssh_keys":[],"hotdish_public_key":"k","tailscale_auth_key":null,"startup_scripts":[],"virt_type":"kvm"}))
    spec.firewall_rules.should be_nil
  end
end
