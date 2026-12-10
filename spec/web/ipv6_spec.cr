require "./support/all"

private def v6_page(vm : Hotdish::VMs::VM) : Hotdish::Web::Presenters::VmPage
  page = Hotdish::Web::Presenters::VmPage.new(vm, "network")
  page.host_name = "local"
  page.image_name = "ubuntu-24.04"
  page.state = "running"
  page.addresses = Hotdish::VMs::IpPool.addresses_for(vm.id)
  page
end

private def v6_vm(name : String = "web01") : Hotdish::VMs::VM
  Hotdish.db.writer.exec("INSERT INTO vms (host_id, name, mac, image_id, vcpus, ram_mb, disk_gb, status) VALUES (1, ?, ?, 1, 2, 4096, 40, 'ready')", name, "52:54:00:aa:00:#{Random::Secure.hex(1)}")
  Hotdish::VMs::Repo.find_by_name!(name)
end

private def actor : Hotdish::Audit::Actor
  Hotdish::Audit::Actor.new("admin")
end

private def fields(pairs : Hash(String, String)) : Hotdish::Web::Params::Fields
  result = Hotdish::Web::Params::Fields.new
  pairs.each { |key, value| result[key] = value }
  result
end

describe "IPv6 on the Network page" do
  it "lists IPv6 blocks apart from IPv4 subnets and explains both ways in" do
    Hotdish::VMs::IpPool.add_subnet(1_i64, "10.0.0.0/28", "10.0.0.1", ["1.1.1.1"], [] of String, actor)
    Hotdish::VMs::IpPool.add_ipv6_block(1_i64, "2a01:4f8:1:2::/64", "2a01:4f8:1:2::2", ["2a01:4ff:ff00::add:1"], true, actor)
    html = WebSpec.render_network(Hotdish::Web::Presenters::NetworkPresenter.networks, {} of Int64 => String)
    html.should contain("IPv4 subnets")
    html.should contain("IPv6 blocks")
    html.should contain("2a01:4f8:1:2::/64")
    html.should contain("Routed to the host")
    html.should contain("Add an IPv6 block")
    html.should contain("Hetzner dedicated servers work this way")
    html.should contain("OVH works this way")
    html.should contain(%(value="2606:4700:4700::1111, 2620:fe::fe"))
    html.scan("2a01:4f8:1:2::/64").size.should eq(1)
  end

  it "escapes what comes back on a failed add" do
    html = WebSpec.render_network([] of Hotdish::Web::Presenters::HostNetwork, {} of Int64 => String, v6_form: Hotdish::Web::Forms::Ipv6Form.new(nil, WebSpec::XSS, "routed", WebSpec::XSS, "", ""), v6_error: WebSpec::XSS)
    html.should_not contain("<script>alert")
  end

  it "adds routed and on-link blocks from form fields" do
    id = Hotdish::Web::Controllers::NetworkController.new(WebSpec.env).add_ipv6_block(fields({"host_id" => "1", "cidr" => "2a01:4f8:1:2::/64", "gateway" => "2a01:4f8:1:2::2", "dns" => "2a01:4ff:ff00::add:1", "mode" => "routed"}), actor)
    Hotdish::VMs::IpPool.find_subnet?(id).not_nil!.routed.should be_true
    id = Hotdish::Web::Controllers::NetworkController.new(WebSpec.env).add_ipv6_block(fields({"host_id" => "1", "cidr" => "2001:db8:5:6::/64", "gateway" => "fe80::1", "dns" => "2606:4700:4700::1111", "mode" => "on_link", "excluded" => "2001:db8:5:6::2"}), actor)
    subnet = Hotdish::VMs::IpPool.find_subnet?(id).not_nil!
    subnet.routed.should be_false
    subnet.excluded.should eq(["2001:db8:5:6::2"])
    expect_raises(Hotdish::VMs::ValidationError, /routed or on_link/) do
      Hotdish::Web::Controllers::NetworkController.new(WebSpec.env).add_ipv6_block(fields({"host_id" => "1", "cidr" => "2001:db8:7::/64", "gateway" => "fe80::1", "dns" => "2606:4700:4700::1111", "mode" => "bridged"}), actor)
    end
  end

  it "lists IPv6 addresses in the ips API with their family" do
    Hotdish::VMs::IpPool.add_ipv6_block(1_i64, "2001:db8:5:6::/64", "fe80::1", ["2606:4700:4700::1111"], false, actor)
    vm = v6_vm
    Hotdish::VMs::IpPool.reserve_ipv6(1_i64, vm.id, "2001:db8:5:6::77")
    rows, _ = Hotdish::Web::Presenters::NetworkPresenter.ips(1_i64)
    row = rows.find { |entry| entry[:address] == "2001:db8:5:6::77" }.not_nil!
    row[:family].should eq(6)
    row[:vm].should eq("web01")
  end

  it "only sends people back to a host's IP tab or the Network page" do
    Hotdish::Web::Controllers::NetworkController.new(WebSpec.env).back_path(fields({"back" => "/hosts/3/ips#ipv6"})).should eq("/hosts/3/ips#ipv6")
    Hotdish::Web::Controllers::NetworkController.new(WebSpec.env).back_path(fields({"back" => "https://evil.example/"})).should eq("/system/network#ipv6")
    Hotdish::Web::Controllers::NetworkController.new(WebSpec.env).back_path(fields({"back" => "/hosts/3/ips\nx"})).should eq("/system/network#ipv6")
  end
end

describe "IPv6 on VM pages" do
  it "shows the IPv6 address in the details and in lists" do
    vm = WebSpec.vm.copy_with(ipv6_address: "2001:db8:5:6::a1")
    page = v6_page(vm)
    page.tab = "settings"
    page.section = "details"
    html = WebSpec.render_vm_show(page)
    html.should contain("IPv6 address")
    html.should contain(%(value="2001:db8:5:6::a1"))
    html.should contain(%(data-copy="#vm_ipv6_value"))
    only = WebSpec.vm(ip: nil).copy_with(ipv6_address: "2001:db8:5:6::a1")
    page = v6_page(only)
    page.tab = "overview"
    WebSpec.render_vm_show(page).should contain("None (IPv6 only)")
  end

  it "offers to add an IPv6 address when the host has a block" do
    Hotdish::VMs::IpPool.add_subnet(1_i64, "10.0.0.0/28", "10.0.0.1", ["1.1.1.1"], [] of String, actor)
    vm = v6_vm
    Hotdish::VMs::IpPool.reserve(1_i64, vm.id)
    html = WebSpec.render_vm_show(v6_page(Hotdish::VMs::Repo.find!(vm.id)))
    html.should contain("has no IPv6 block")
    Hotdish::VMs::IpPool.add_ipv6_block(1_i64, "2001:db8:5:6::/64", "fe80::1", ["2606:4700:4700::1111"], false, actor)
    html = WebSpec.render_vm_show(v6_page(Hotdish::VMs::Repo.find!(vm.id)))
    html.should contain("Add IPv6 address")
    html.should contain(%(name="family" value="6"))
  end

  it "offers to change the IPv6 address and says it's routed" do
    Hotdish::VMs::IpPool.add_subnet(1_i64, "10.0.0.0/28", "10.0.0.1", ["1.1.1.1"], [] of String, actor)
    Hotdish::VMs::IpPool.add_ipv6_block(1_i64, "2a01:4f8:1:2::/64", "2a01:4f8:1:2::2", ["2a01:4ff:ff00::add:1"], true, actor)
    vm = v6_vm
    Hotdish::VMs::IpPool.reserve(1_i64, vm.id)
    Hotdish::VMs::IpPool.reserve_ipv6(1_i64, vm.id, "2a01:4f8:1:2::77")
    html = WebSpec.render_vm_show(v6_page(Hotdish::VMs::Repo.find!(vm.id)))
    html.should contain("Change IPv6 address")
    html.should contain("2a01:4f8:1:2::77")
    html.should contain("Routed to this VM through local")
    html.should contain(%(data-copy="#network_ipv6_value_0"))
    html.should contain("Another IPv6 address")
    Hotdish::VMs::IpPool.reserve_ipv6(1_i64, vm.id, "2a01:4f8:1:2::78")
    html = WebSpec.render_vm_show(v6_page(Hotdish::VMs::Repo.find!(vm.id)))
    html.should contain(%(data-copy="#network_ipv6_value_1"))
    html.should contain("2a01:4f8:1:2::78")
  end

  it "hides IPv4 forms for an IPv6-only VM" do
    Hotdish::VMs::IpPool.add_ipv6_block(1_i64, "2001:db8:5:6::/64", "fe80::1", ["2606:4700:4700::1111"], false, actor)
    vm = v6_vm
    Hotdish::VMs::IpPool.reserve_ipv6(1_i64, vm.id, nil, Hotdish::VMs::IpPool::VlanMatch.any, true)
    html = WebSpec.render_vm_show(v6_page(Hotdish::VMs::Repo.find!(vm.id)))
    html.should_not contain("Add an IP</h3>")
    html.should_not contain("Main address</h2>")
    html.should contain("Change IPv6 address")
  end

  it "explains IPv6 only on the New VM form" do
    html = WebSpec.render_vms_new(Hotdish::Web::Forms::CreateForm.defaults)
    html.should contain(%(name="ip_version"))
    html.should contain("IPv6 only")
    html.should contain("can't reach anything that's IPv4 only")
    html.should contain(%(name="address6"))
  end
end

describe "IPv6 in params and the API" do
  it "reads the address version and IPv6 address for create" do
    params = Hotdish::Web::Params.create(fields({"name" => "web01", "ip_version" => "ipv6", "address6" => "2001:db8:5:6::9"}))
    params.ip_version.should eq("ipv6")
    params.address6.should eq("2001:db8:5:6::9")
    Hotdish::Web::Params.create(fields({"name" => "web01"})).ip_version.should eq("both")
    Hotdish::Web::Params.create(fields({"name" => "web01", "ip_version" => "6"})).ip_version.should eq("ipv6")
    expect_raises(Hotdish::VMs::ValidationError) { Hotdish::Web::Params.create(fields({"name" => "web01", "ip_version" => "ipx"})) }
    Hotdish::Web::Params.family(fields({"family" => "ipv6"})).should eq(6)
    Hotdish::Web::Params.family(fields({} of String => String)).should be_nil
  end

  it "returns the IPv6 address in VM JSON" do
    Hotdish::VMs::IpPool.add_ipv6_block(1_i64, "2001:db8:5:6::/64", "fe80::1", ["2606:4700:4700::1111"], false, actor)
    vm = v6_vm
    Hotdish::VMs::IpPool.reserve_ipv6(1_i64, vm.id, "2001:db8:5:6::77", Hotdish::VMs::IpPool::VlanMatch.any, true)
    json = JSON.parse(Hotdish::Web::Presenters::VMPresenter.current_json(Hotdish::VMs::Repo.find!(vm.id)).to_json)
    json["ipv6_address"].as_s.should eq("2001:db8:5:6::77")
    json["ip_address"].raw.should be_nil
  end
end
