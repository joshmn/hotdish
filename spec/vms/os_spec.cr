require "./support/all"

private def create(host : VMSpec::StubHost, os : String?, name : String = "web01") : Hotdish::VMs::VM
  vm, _ = Hotdish::VMs::Service.create(VMSpec.params(name, protect: false, os: os), VMSpec.actor)
  VMSpec.wait_idle
  host.calls.clear
  host.execs.clear
  Hotdish::VMs::Repo.find!(vm.id)
end

describe "creating VMs from other systems" do
  it "builds the provision spec from the system's profile" do
    host = VMSpec.setup
    VMSpec.seed_pool
    vm = create(host, "almalinux-9")
    spec = host.provisioned.last
    spec.image.name.should eq("almalinux-9")
    spec.image.osinfo.should eq("almalinux9")
    spec.image.osinfo_fallback.should eq("linux2022")
    spec.image.admin_group.should eq("wheel")
    spec.image.unlock_guest_agent.should be_true
    spec.image.network_renderer.should eq("networkmanager")
    spec.image.source_url.should end_with("AlmaLinux-9-GenericCloud-latest.x86_64.qcow2")
    spec.username.should eq("almalinux")
    vm.username.should eq("almalinux")
    Hotdish::VMs::GuestOs.label_for(vm).should eq("AlmaLinux 9")
  end

  it "picks the arm64 image on an arm64 host" do
    host = VMSpec::StubHost.new
    host.arch = "arm64"
    VMSpec.setup(host)
    VMSpec.seed_pool
    create(host, "debian-13")
    host.provisioned.last.image.name.should eq("debian-13-arm64")
    host.provisioned.last.username.should eq("debian")
  end

  it "uses the Defaults username for every system when one is set" do
    host = VMSpec.setup
    VMSpec.seed_pool
    Hotdish::Settings.set("vm.username", "ops")
    create(host, "fedora-45").username.should eq("ops")
  end

  it "refuses a system it doesn't know" do
    VMSpec.setup
    VMSpec.seed_pool
    error = expect_raises(Hotdish::VMs::ValidationError) { Hotdish::VMs::Service.create(VMSpec.params(os: "windows-95"), VMSpec.actor) }
    error.message.to_s.should contain("there's no operating system called windows-95")
  end

  it "refuses a system that's turned off" do
    VMSpec.setup
    VMSpec.seed_pool
    Hotdish.db.writer.exec("UPDATE images SET enabled = 0 WHERE name = 'rocky-9'")
    error = expect_raises(Hotdish::VMs::ValidationError) { Hotdish::VMs::Service.create(VMSpec.params(os: "rocky-9"), VMSpec.actor) }
    error.message.to_s.should contain("Rocky Linux 9 isn't available")
  end

  it "refuses anything but Ubuntu on a server whose agent is too old" do
    host = VMSpec.setup
    VMSpec.seed_pool
    host.features = Set(String).new
    error = expect_raises(Hotdish::VMs::ValidationError) { Hotdish::VMs::Service.create(VMSpec.params(os: "debian-12"), VMSpec.actor) }
    error.message.to_s.should contain("its agent is too old to make anything but Ubuntu VMs")
    create(host, "ubuntu-22.04").username.should eq("ubuntu")
  end

  it "defaults to the Defaults image by system, on either arch" do
    VMSpec.setup
    Hotdish::Settings.set("vm.image", "debian-12")
    Hotdish::VMs::Images.default_for("amd64").not_nil!.name.should eq("debian-12")
    Hotdish::VMs::Images.default_for("arm64").not_nil!.name.should eq("debian-12-arm64")
  end

  it "lists the systems available for an arch" do
    VMSpec.setup
    Hotdish::VMs::Images.available("amd64").map(&.id).first.should eq("ubuntu-24.04")
    Hotdish.db.writer.exec("UPDATE images SET enabled = 0 WHERE name = 'fedora-45'")
    Hotdish::VMs::Images.available("amd64").map(&.id).should_not contain("fedora-45")
    Hotdish::VMs::Images.available("arm64").map(&.id).should contain("fedora-45")
  end
end

describe "changing addresses on NetworkManager systems" do
  it "writes a keyfile and activates it with nmcli instead of netplan" do
    host = VMSpec.setup
    VMSpec.seed_pool
    vm = create(host, "rocky-9")
    host.apply_switches_address = "10.0.0.9"
    job_id = Hotdish::VMs::Service.change_ip(vm, "10.0.0.9", VMSpec.actor)
    VMSpec.wait_idle
    Hotdish::Jobs.find(job_id).not_nil!.status.should eq("succeeded")
    content, mode = host.written["/etc/NetworkManager/system-connections/hotdish-main.nmconnection"]
    mode.should eq(0o600)
    content.should contain("mac-address=#{vm.mac.upcase}")
    content.should contain("address1=10.0.0.9/28")
    content.should contain("gateway=10.0.0.1")
    content.should contain("dns=1.1.1.1;9.9.9.9;")
    host.written.has_key?("/etc/netplan/50-hotdish.yaml").should be_false
    host.execs.should contain(["/bin/bash", "-c", Hotdish::GuestNet::Scripts::NM_ACTIVATE, "hotdish", vm.mac, Hotdish::GuestNet::Keyfile.main_uuid(vm.mac)])
    host.execs.none? { |argv| argv.includes?("netplan") || argv.includes?(Hotdish::VMs::GuestOs::DEMOTE_CLOUD_INIT_NETPLAN) }.should be_true
    Hotdish::VMs::Repo.find!(vm.id).ip_address.should eq("10.0.0.9")
  end

  it "keeps netplan on Debian" do
    host = VMSpec.setup
    VMSpec.seed_pool
    vm = create(host, "debian-12")
    host.apply_switches_address = "10.0.0.9"
    Hotdish::VMs::Service.change_ip(vm, "10.0.0.9", VMSpec.actor)
    VMSpec.wait_idle
    host.written.has_key?("/etc/netplan/50-hotdish.yaml").should be_true
    host.execs.should contain(["netplan", "apply"])
  end
end

describe Hotdish::GuestNet::Keyfile do
  it "renders a main profile with every address, an on-link route and stable uuid" do
    addresses = [Hotdish::GuestNet::Keyfile::Address.new("203.0.113.7", 32), Hotdish::GuestNet::Keyfile::Address.new("203.0.113.8", 32)]
    text = Hotdish::GuestNet::Keyfile.main("52:54:00:aa:bb:cc", addresses, "198.51.100.1", ["1.1.1.1"], on_link: true)
    text.should contain("address1=203.0.113.7/32\naddress2=203.0.113.8/32\n")
    text.should contain("route1=0.0.0.0/0,198.51.100.1\nroute1_options=onlink=true\n")
    text.should_not contain("gateway=")
    text.should contain("uuid=#{Hotdish::GuestNet::Keyfile.main_uuid("52:54:00:AA:BB:CC")}")
    Hotdish::GuestNet::Keyfile.main_uuid("52:54:00:aa:bb:cc").should match(/\A[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/)
  end

  it "adds IPv6 with an on-link default route, and turns IPv4 off for an IPv6-only VM" do
    v6 = Hotdish::GuestNet::Keyfile::V6.new([Hotdish::GuestNet::Keyfile::Address.new("2a01:4f8::10", 128)], "fe80::1", ["2606:4700:4700::1111"])
    dual = Hotdish::GuestNet::Keyfile.main("52:54:00:aa:bb:cc", [Hotdish::GuestNet::Keyfile::Address.new("10.0.0.2", 24)], "10.0.0.1", [] of String, false, v6)
    dual.should contain("[ipv4]\nmethod=manual\naddress1=10.0.0.2/24\ngateway=10.0.0.1\n")
    dual.should contain("[ipv6]\nmethod=manual\naddr-gen-mode=eui64\naddress1=2a01:4f8::10/128\nroute1=::/0,fe80::1\nroute1_options=onlink=true\ndns=2606:4700:4700::1111;\n")
    only = Hotdish::GuestNet::Keyfile.main("52:54:00:aa:bb:cc", [] of Hotdish::GuestNet::Keyfile::Address, "", [] of String, false, v6)
    only.should contain("[ipv4]\nmethod=disabled\n")
    expect_raises(Hotdish::GuestNet::Error) { Hotdish::GuestNet::Keyfile.main("52:54:00:aa:bb:cc", [] of Hotdish::GuestNet::Keyfile::Address, "", [] of String, false, Hotdish::GuestNet::Keyfile::V6.new([Hotdish::GuestNet::Keyfile::Address.new("10.0.0.9", 64)], "fe80::1", [] of String)) }
  end

  it "refuses input that would break the file" do
    expect_raises(Hotdish::GuestNet::Error) { Hotdish::GuestNet::Keyfile.main("nope", [Hotdish::GuestNet::Keyfile::Address.new("10.0.0.2", 24)], "10.0.0.1", [] of String) }
    expect_raises(Hotdish::GuestNet::Error) { Hotdish::GuestNet::Keyfile.main("52:54:00:aa:bb:cc", [Hotdish::GuestNet::Keyfile::Address.new("10.0.0.2\n[x]", 24)], "10.0.0.1", [] of String) }
    expect_raises(Hotdish::GuestNet::Error) { Hotdish::GuestNet::Keyfile.main("52:54:00:aa:bb:cc", [] of Hotdish::GuestNet::Keyfile::Address, "10.0.0.1", [] of String) }
  end
end
