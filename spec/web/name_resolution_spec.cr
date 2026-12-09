require "./support/all"

private def from_json(text : String) : Hotdish::Web::Params::Fields
  Hotdish::Web::Params.from_json(JSON.parse(text).as_h)
end

private def add_key(name : String) : Int64
  Hotdish.db.writer.exec("INSERT INTO ssh_keys (name, public_key, fingerprint) VALUES (?, ?, ?)", name, "ssh-ed25519 AAAA #{name}", "SHA256:#{name}").last_insert_id
end

describe "naming things in a create request" do
  it "turns SSH key names into ids and still takes ids" do
    laptop = add_key("laptop")
    desktop = add_key("desktop")
    Hotdish::Web::Params.ssh_key_ids(from_json(%({"ssh_keys": ["laptop", "Desktop"]}))).should eq([laptop, desktop])
    Hotdish::Web::Params.ssh_key_ids(from_json(%({"ssh_key_ids": ["desktop", #{laptop}]}))).should eq([desktop, laptop])
    Hotdish::Web::Params.create(from_json(%({"name": "a", "ssh_keys": ["laptop"]}))).ssh_key_ids.should eq([laptop])
  end

  it "tells an empty list from no list and refuses a name it doesn't know" do
    add_key("laptop")
    Hotdish::Web::Params.ssh_key_ids(from_json(%({"ssh_keys": []}))).should eq([] of Int64)
    Hotdish::Web::Params.ssh_key_ids(from_json(%({"name": "a"}))).should be_nil
    expect_raises(Hotdish::VMs::ValidationError, /no SSH key named nope/) { Hotdish::Web::Params.ssh_key_ids(from_json(%({"ssh_keys": ["nope"]}))) }
  end

  it "turns private network names into ids, using the host to tell two apart" do
    Hotdish.db.writer.exec("INSERT INTO hosts (id, name, kind) VALUES (2, 'pv2', 'remote')")
    first = Hotdish::PrivateNetworks::Repo.insert(1_i64, "backend")
    second = Hotdish::PrivateNetworks::Repo.insert(2_i64, "backend")
    only = Hotdish::PrivateNetworks::Repo.insert(2_i64, "db")
    Hotdish::Web::Params.private_network_ids(from_json(%({"private_networks": ["db"]}))).should eq([only.id])
    Hotdish::Web::Params.private_network_ids(from_json(%({"private_networks": ["backend"], "host": "pv2"}))).should eq([second.id])
    Hotdish::Web::Params.private_network_ids(from_json(%({"private_network_ids": ["backend", #{only.id}], "host": "local"}))).should eq([first.id, only.id])
    expect_raises(Hotdish::VMs::ValidationError, /more than one host has a private network named backend/) { Hotdish::Web::Params.private_network_ids(from_json(%({"private_networks": ["backend"]}))) }
    expect_raises(Hotdish::VMs::ValidationError, /no private network named nope/) { Hotdish::Web::Params.private_network_ids(from_json(%({"private_networks": ["nope"]}))) }
  end

  it "reads several scripts and firewalls by name from their list keys" do
    rails = Hotdish::VMs::Scripts.create("10-rails", "echo hi", Hotdish::Audit::Actor.system)
    redis = Hotdish::VMs::Scripts.create("20-redis", "echo hi", Hotdish::Audit::Actor.system)
    Hotdish::Web::Params.script_ids(from_json(%({"scripts": ["20-redis", "10-rails"]}))).should eq([redis.id, rails.id])
    web = Hotdish::Firewalls::Service.create("lab-only", [] of Hotdish::Firewalls::RuleInput, Hotdish::Audit::Actor.system)
    Hotdish::Web::Params.firewall_ids(from_json(%({"firewalls": ["lab-only"]}))).should eq([web.id])
  end
end
