require "./support/all"

describe "private networks on NetworkManager systems" do
  it "writes a keyfile, brings it up with nmcli and trusts it in firewalld" do
    host = PrivateNetworkSpec.setup
    host.add_vm("alma01")
    vm = PrivateNetworkSpec.vm("alma01", image: "almalinux-9")
    network = Hotdish::PrivateNetworks::Service.create(1_i64, "backend", PrivateNetworkSpec.actor)
    job_id = Hotdish::PrivateNetworks::Service.join(network, vm, PrivateNetworkSpec.actor)
    PrivateNetworkSpec.wait_idle
    Hotdish::Jobs.find(job_id).not_nil!.status.should eq("succeeded")
    member = Hotdish::PrivateNetworks::Repo.member?(network.id, vm.id).not_nil!

    content, mode = host.files["alma01:/etc/NetworkManager/system-connections/hotdish-private-#{network.id}.nmconnection"]
    mode.should eq(0o600)
    content.should contain("id=hotdish-private-#{network.id}")
    content.should contain("mac-address=#{member.mac.upcase}")
    content.should contain("address1=#{member.address}/24")
    content.should contain("never-default=true")
    content.should contain("zone=trusted")
    host.files.keys.none?(&.includes?("/etc/netplan/")).should be_true
    host.commands.should contain(["alma01", "/bin/bash", "-c", Hotdish::GuestNet::Scripts::NM_PRIVATE_UP, "hotdish", "hotdish-private-#{network.id}"])
    host.commands.should contain(["alma01", "/bin/sh", "-c", Hotdish::GuestNet::Scripts::FIREWALLD_TRUST, "hotdish", member.mac])
    host.commands.any? { |command| command.includes?("netplan") }.should be_false
  end

  it "removes the keyfile through nmcli when the VM leaves" do
    host = PrivateNetworkSpec.setup
    host.add_vm("rocky01")
    vm = PrivateNetworkSpec.vm("rocky01", image: "rocky-9")
    network = Hotdish::PrivateNetworks::Service.create(1_i64, "backend", PrivateNetworkSpec.actor)
    Hotdish::PrivateNetworks::Service.join(network, vm, PrivateNetworkSpec.actor)
    PrivateNetworkSpec.wait_idle
    host.commands.clear
    Hotdish::PrivateNetworks::Service.leave(network, vm, PrivateNetworkSpec.actor)
    PrivateNetworkSpec.wait_idle
    path = "/etc/NetworkManager/system-connections/hotdish-private-#{network.id}.nmconnection"
    host.commands.should contain(["rocky01", "/bin/bash", "-c", Hotdish::GuestNet::Scripts::NM_PRIVATE_DOWN, "hotdish", "hotdish-private-#{network.id}", path])
    host.commands.any? { |command| command.includes?("netplan") || command.includes?(Hotdish::GuestNet::Scripts::UFW_DENY) }.should be_false
    Hotdish::PrivateNetworks::Repo.member?(network.id, vm.id).should be_nil
  end

  it "keeps using netplan and ufw on Debian" do
    host = PrivateNetworkSpec.setup
    host.add_vm("deb01")
    vm = PrivateNetworkSpec.vm("deb01", image: "debian-12")
    network = Hotdish::PrivateNetworks::Service.create(1_i64, "backend", PrivateNetworkSpec.actor)
    Hotdish::PrivateNetworks::Service.join(network, vm, PrivateNetworkSpec.actor)
    PrivateNetworkSpec.wait_idle
    host.files.has_key?("deb01:#{network.netplan_path}").should be_true
    host.commands.should contain(["deb01", "netplan", "apply"])
    host.commands.should contain(["deb01", "/bin/sh", "-c", Hotdish::GuestNet::Scripts::UFW_ALLOW, "hotdish", network.interface])
  end
end
