require "../spec_helper"
require "yaml"
require "./support/builders"
require "../../src/hotdish/local_host/local_host"

describe Hotdish::LocalHost::CloudInit do
  it "renders user-data with the expected structure" do
    rendered = Hotdish::LocalHost::CloudInit.render(SpecSupport::Builders.spec)
    rendered[:user_data].should start_with("#cloud-config\n")
    data = YAML.parse(rendered[:user_data])
    data["hostname"].as_s.should eq("web01")
    data["manage_etc_hosts"].as_bool.should be_true
    data["ssh_pwauth"].as_bool.should be_false
    data["package_update"].as_bool.should be_true
    data["packages"].as_a.map(&.as_s).should eq(["qemu-guest-agent"])
    users = data["users"].as_a
    users.size.should eq(1)
    user = users.first
    user["name"].as_s.should eq("ubuntu")
    user["groups"].as_a.map(&.as_s).should eq(["sudo"])
    user["shell"].as_s.should eq("/bin/bash")
    user["sudo"].as_s.should eq("ALL=(ALL) NOPASSWD:ALL")
    user["lock_passwd"].as_bool.should be_true
    user["ssh_authorized_keys"].as_a.map(&.as_s).should eq(["ssh-ed25519 AAAAuser user@laptop", "ssh-ed25519 AAAAhotdish hotdish@panel"])
    files = data["write_files"].as_a
    files.size.should eq(1)
    files.first["path"].as_s.should eq("/etc/cloud/cloud.cfg.d/99-hotdish.cfg")
    files.first["content"].as_s.should eq("network: {config: disabled}\n")
    data["runcmd"].as_a.map(&.as_s).should eq(["systemctl start qemu-guest-agent", "systemctl enable --now fstrim.timer"])
  end

  it "keeps secrets and scripts out of user-data" do
    spec = SpecSupport::Builders.spec(tailscale_key: "tskey-auth-secret", scripts: [Hotdish::HostTypes::StartupScript.new("baseline", "echo hi")])
    rendered = Hotdish::LocalHost::CloudInit.render(spec)
    rendered[:user_data].should_not contain("tskey")
    rendered[:user_data].should_not contain("echo hi")
    rendered[:meta_data].should_not contain("tskey")
    rendered[:network_config].should_not contain("tskey")
  end

  it "does not repeat a key that is already the hotdish key" do
    spec = SpecSupport::Builders.spec(ssh_keys: ["ssh-ed25519 AAAAhotdish hotdish@panel", "  ssh-ed25519 AAAAuser user@laptop  ", ""])
    keys = YAML.parse(Hotdish::LocalHost::CloudInit.render(spec)[:user_data])["users"][0]["ssh_authorized_keys"].as_a.map(&.as_s)
    keys.should eq(["ssh-ed25519 AAAAhotdish hotdish@panel", "ssh-ed25519 AAAAuser user@laptop"])
  end

  it "survives hostile ssh key comments" do
    hostile = "ssh-ed25519 AAAAx evil\"\n  - injected: true\n#{"\\"}n: {bad"
    spec = SpecSupport::Builders.spec(ssh_keys: [hostile])
    data = YAML.parse(Hotdish::LocalHost::CloudInit.render(spec)[:user_data])
    data["users"][0]["ssh_authorized_keys"].as_a.map(&.as_s).first.should eq(hostile)
    data["users"].as_a.size.should eq(1)
    data.as_h.keys.map(&.as_s).should_not contain("injected")
  end

  it "renders meta-data with an instance id and hostname" do
    data = YAML.parse(Hotdish::LocalHost::CloudInit.render(SpecSupport::Builders.spec)[:meta_data])
    data["local-hostname"].as_s.should eq("web01")
    data["instance-id"].as_s.should eq("hotdish-web01-525400aabb10")
  end

  it "renders network-config v2 matched by mac" do
    data = YAML.parse(Hotdish::LocalHost::CloudInit.render(SpecSupport::Builders.spec)[:network_config])
    data["version"].as_i.should eq(2)
    eth0 = data["ethernets"]["eth0"]
    eth0["match"]["macaddress"].as_s.should eq("52:54:00:aa:bb:10")
    eth0["set-name"].as_s.should eq("eth0")
    eth0["addresses"].as_a.map(&.as_s).should eq(["10.77.0.10/24"])
    eth0["routes"].as_a.size.should eq(1)
    eth0["routes"][0]["to"].as_s.should eq("default")
    eth0["routes"][0]["via"].as_s.should eq("10.77.0.1")
    eth0["nameservers"]["addresses"].as_a.map(&.as_s).should eq(["1.1.1.1", "9.9.9.9"])
    data["ethernets"].as_h.size.should eq(1)
  end

  it "rejects a bad vm name" do
    expect_raises(Hotdish::LocalHost::CloudInit::Error, /isn't a valid VM name/) do
      Hotdish::LocalHost::CloudInit.render(SpecSupport::Builders.spec(name: "Web 01\nfoo"))
    end
  end

  it "rejects an unknown image family" do
    spec = SpecSupport::Builders.spec
    other = Hotdish::HostTypes::ProvisionSpec.new(spec.name, spec.vcpus, spec.ram_mb, spec.disk_gb, SpecSupport::Builders.image("arm64", "plan9"), spec.network, spec.username, spec.ssh_keys, spec.hotdish_public_key, nil, spec.startup_scripts, spec.virt_type)
    expect_raises(Hotdish::LocalHost::CloudInit::Error, /family/) { Hotdish::LocalHost::CloudInit.render(other) }
  end

  it "adds an on-link default route when asked and allows a slash 32" do
    network = SpecSupport::Builders.network(address: "203.0.113.7", prefix: 32, gateway: "198.51.100.1", on_link: true)
    data = YAML.parse(Hotdish::LocalHost::CloudInit.render(SpecSupport::Builders.spec(network: network))[:network_config])
    eth = data["network"]? ? data["network"]["ethernets"]["eth0"] : data["ethernets"]["eth0"]
    eth["addresses"].as_a.map(&.as_s).should eq(["203.0.113.7/32"])
    route = eth["routes"].as_a.first
    route["to"].as_s.should eq("default")
    route["via"].as_s.should eq("198.51.100.1")
    route["on-link"].as_bool.should be_true
  end

  it "leaves on-link out of the route by default" do
    data = YAML.parse(Hotdish::LocalHost::CloudInit.render(SpecSupport::Builders.spec)[:network_config])
    data["ethernets"]["eth0"]["routes"].as_a.first.as_h.has_key?("on-link").should be_false
  end

  it "adds an on-link IPv6 address and route for an on-link block" do
    v6 = Hotdish::HostTypes::AddressSpec.new("2001:db8:5:6::a1b2", 64, "fe80::1", ["2606:4700:4700::1111"], true, false)
    network = SpecSupport::Builders.network.copy_with(ipv6: v6)
    rendered = Hotdish::LocalHost::CloudInit.render(SpecSupport::Builders.spec(network: network))[:network_config]
    eth0 = YAML.parse(rendered)["ethernets"]["eth0"]
    eth0["dhcp4"].as_bool.should be_false
    eth0["dhcp6"].as_bool.should be_false
    eth0["accept-ra"].as_bool.should be_false
    eth0["addresses"].as_a.map(&.as_s).should eq(["10.77.0.10/24", "2001:db8:5:6::a1b2/64"])
    routes = eth0["routes"].as_a
    routes.map { |route| {route["to"].as_s, route["via"].as_s, route["on-link"]?.try(&.as_bool)} }.should eq([
      {"default", "10.77.0.1", nil},
      {"default", "fe80::1", true},
    ])
    eth0["nameservers"]["addresses"].as_a.map(&.as_s).should eq(["1.1.1.1", "9.9.9.9", "2606:4700:4700::1111"])
  end

  it "gives a routed IPv6 address a /128 and the server as its gateway" do
    v6 = Hotdish::HostTypes::AddressSpec.new("2a01:4f8:1:2::77", 128, "2a01:4f8:1:2::2", ["2a01:4ff:ff00::add:1"], true, true)
    network = SpecSupport::Builders.network.copy_with(ipv6: v6)
    eth0 = YAML.parse(Hotdish::LocalHost::CloudInit.render(SpecSupport::Builders.spec(network: network))[:network_config])["ethernets"]["eth0"]
    eth0["addresses"].as_a.map(&.as_s).should eq(["10.77.0.10/24", "2a01:4f8:1:2::77/128"])
    eth0["routes"].as_a.last["via"].as_s.should eq("2a01:4f8:1:2::2")
    eth0["routes"].as_a.last["on-link"].as_bool.should be_true
  end

  it "renders an IPv6-only vm with no IPv4 at all" do
    network = Hotdish::HostTypes::NetworkSpec.new("br0", "52:54:00:aa:bb:10", "2001:db8:5:6::a1b2", 64, "fe80::1", ["2606:4700:4700::1111", "2620:fe::fe"], true)
    rendered = Hotdish::LocalHost::CloudInit.render(SpecSupport::Builders.spec(network: network))[:network_config]
    eth0 = YAML.parse(rendered)["ethernets"]["eth0"]
    eth0["addresses"].as_a.map(&.as_s).should eq(["2001:db8:5:6::a1b2/64"])
    eth0["routes"].as_a.map { |route| route["via"].as_s }.should eq(["fe80::1"])
    eth0["accept-ra"].as_bool.should be_false
    eth0["nameservers"]["addresses"].as_a.map(&.as_s).should eq(["2606:4700:4700::1111", "2620:fe::fe"])
    rendered.should_not contain("10.")
  end

  it "keeps the IPv4-only network-config exactly as before" do
    rendered = Hotdish::LocalHost::CloudInit.render(SpecSupport::Builders.spec)[:network_config]
    rendered.should_not contain("accept-ra")
    rendered.should_not contain("dhcp")
  end

  it "puts extra addresses on eth0 with one default route per family when they share a gateway" do
    extras = [
      Hotdish::HostTypes::AddressSpec.new("10.77.0.11", 24, "10.77.0.1", ["1.1.1.1"]),
      Hotdish::HostTypes::AddressSpec.new("2001:db8:5:6::a1b3", 64, "fe80::1", ["2606:4700:4700::1111"], true),
    ]
    v6 = Hotdish::HostTypes::AddressSpec.new("2001:db8:5:6::a1b2", 64, "fe80::1", ["2606:4700:4700::1111"], true)
    network = SpecSupport::Builders.network.copy_with(ipv6: v6, extra: extras)
    eth0 = YAML.parse(Hotdish::LocalHost::CloudInit.render(SpecSupport::Builders.spec(network: network))[:network_config])["ethernets"]["eth0"]
    eth0["addresses"].as_a.map(&.as_s).should eq(["10.77.0.10/24", "2001:db8:5:6::a1b2/64", "10.77.0.11/24", "2001:db8:5:6::a1b3/64"])
    eth0["routes"].as_a.map { |route| route["via"].as_s }.should eq(["10.77.0.1", "fe80::1"])
    eth0.as_h.has_key?("routing-policy").should be_false
  end

  it "routes replies from an extra address with its own gateway through a table of its own" do
    extra = Hotdish::HostTypes::AddressSpec.new("192.0.2.5", 28, "192.0.2.1", ["1.1.1.1"])
    network = SpecSupport::Builders.network.copy_with(extra: [extra])
    eth0 = YAML.parse(Hotdish::LocalHost::CloudInit.render(SpecSupport::Builders.spec(network: network))[:network_config])["ethernets"]["eth0"]
    routes = eth0["routes"].as_a
    routes.map { |route| {route["to"].as_s, route["via"]?.try(&.as_s), route["table"]?.try(&.as_i)} }.should eq([
      {"default", "10.77.0.1", nil},
      {"default", "192.0.2.1", 101},
      {"192.0.2.0/28", nil, 101},
    ])
    eth0["routing-policy"].as_a.map { |rule| {rule["from"].as_s, rule["table"].as_i, rule["priority"].as_i} }.should eq([{"192.0.2.5/32", 101, 100}])
  end

  it "leaves policy routes out of cloud-init for NetworkManager systems" do
    entries = [
      Hotdish::HostTypes::AddressSpec.new("10.77.0.10", 24, "10.77.0.1", ["1.1.1.1"]),
      Hotdish::HostTypes::AddressSpec.new("192.0.2.5", 28, "192.0.2.1", ["1.1.1.1"]),
    ]
    rendered = Hotdish::LocalHost::CloudInit::NetworkConfig.new("52:54:00:aa:bb:10", entries, false).to_s
    eth0 = YAML.parse(rendered)["ethernets"]["eth0"]
    eth0["routes"].as_a.map { |route| {route["to"].as_s, route["via"].as_s} }.should eq([{"0.0.0.0/0", "10.77.0.1"}])
    rendered.should_not contain("table")
    rendered.should_not contain("routing-policy")
  end

  it "rejects an IPv6 slot that holds an IPv4 address" do
    bad = SpecSupport::Builders.network.copy_with(ipv6: Hotdish::HostTypes::AddressSpec.new("10.0.0.9", 24, "10.0.0.1", ["1.1.1.1"]))
    expect_raises(Hotdish::LocalHost::CloudInit::Error, /ipv6/) { Hotdish::LocalHost::CloudInit.render(SpecSupport::Builders.spec(network: bad)) }
  end

  it "rejects an invalid mac and a missing key set" do
    spec = SpecSupport::Builders.spec
    bad_network = Hotdish::HostTypes::NetworkSpec.new("br0", "nope", "10.0.0.2", 24, "10.0.0.1", ["1.1.1.1"])
    bad = Hotdish::HostTypes::ProvisionSpec.new(spec.name, spec.vcpus, spec.ram_mb, spec.disk_gb, spec.image, bad_network, spec.username, spec.ssh_keys, spec.hotdish_public_key, nil, spec.startup_scripts, spec.virt_type)
    expect_raises(Hotdish::LocalHost::CloudInit::Error, /MAC/) { Hotdish::LocalHost::CloudInit.render(bad) }
    keyless = Hotdish::HostTypes::ProvisionSpec.new(spec.name, spec.vcpus, spec.ram_mb, spec.disk_gb, spec.image, spec.network, spec.username, [] of String, "", nil, spec.startup_scripts, spec.virt_type)
    expect_raises(Hotdish::LocalHost::CloudInit::Error, /ssh key/) { Hotdish::LocalHost::CloudInit.render(keyless) }
  end
end
