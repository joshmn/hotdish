require "../spec_helper"
require "yaml"
require "./support/builders"
require "./support/stubs"
require "../../src/hotdish/local_host/local_host"

describe Hotdish::LocalHost::CloudInit do
  it "renders user-data with the expected structure" do
    rendered = Hotdish::LocalHost::CloudInit.render(SpecSupport::Builders.spec.copy_with(watchdog: false))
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
    other = Hotdish::HostTypes::ProvisionSpec.new(spec.name, spec.vcpus, spec.ram_mb, spec.disk_gb, SpecSupport::Builders.image("arm64", "rocky"), spec.network, spec.username, spec.ssh_keys, spec.hotdish_public_key, nil, spec.startup_scripts, spec.virt_type)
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

  it "rejects an invalid mac and a missing key set" do
    spec = SpecSupport::Builders.spec
    bad_network = Hotdish::HostTypes::NetworkSpec.new("br0", "nope", "10.0.0.2", 24, "10.0.0.1", ["1.1.1.1"])
    bad = Hotdish::HostTypes::ProvisionSpec.new(spec.name, spec.vcpus, spec.ram_mb, spec.disk_gb, spec.image, bad_network, spec.username, spec.ssh_keys, spec.hotdish_public_key, nil, spec.startup_scripts, spec.virt_type)
    expect_raises(Hotdish::LocalHost::CloudInit::Error, /MAC/) { Hotdish::LocalHost::CloudInit.render(bad) }
    keyless = Hotdish::HostTypes::ProvisionSpec.new(spec.name, spec.vcpus, spec.ram_mb, spec.disk_gb, spec.image, spec.network, spec.username, [] of String, "", nil, spec.startup_scripts, spec.virt_type)
    expect_raises(Hotdish::LocalHost::CloudInit::Error, /ssh key/) { Hotdish::LocalHost::CloudInit.render(keyless) }
  end
end
