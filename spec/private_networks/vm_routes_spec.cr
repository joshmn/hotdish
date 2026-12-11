require "./support/all"
require "./support/browser"
require "../../src/hotdish/web/presenters/vm_presenter"

private def vm_flash(reply : PrivateNetworkBrowser::Reply) : String
  cookie = reply.headers.get?("Set-Cookie").try(&.find(&.starts_with?("hotdish_flash="))) || ""
  URI.decode_www_form(cookie.split(";").first.sub("hotdish_flash=", ""))
end

describe "private networks from the vm page" do
  it "joins and leaves through the vm routes and lands back on the network tab" do
    host = PrivateNetworkSpec.setup
    host.add_vm("web01")
    vm = PrivateNetworkSpec.vm("web01")
    network = Hotdish::PrivateNetworks::Service.create(1_i64, "backend", PrivateNetworkSpec.actor)
    browser = PrivateNetworkBrowser.session
    browser.post("/vms/web01/private-networks", [{"network_id", network.id.to_s}], with_csrf: false).status.should eq(403)
    joined = browser.post("/vms/web01/private-networks", [{"network_id", network.id.to_s}])
    joined.status.should eq(302)
    joined.location.should eq("/vms/web01/network")
    vm_flash(joined).should contain("Adding web01 to backend")
    PrivateNetworkSpec.wait_idle
    Hotdish::PrivateNetworks::Repo.member?(network.id, vm.id).should_not be_nil
    host.nic_count("web01").should eq(1)
    join_job = Hotdish::Jobs.for_subject("private_network", network.id).first
    join_job.kind.should eq("private_network.join")
    join_job.vm_id.should eq(vm.id)
    join_job.subject.label.should eq("backend")
    browser.get("/network/private/#{network.id}").body.should contain("/jobs/#{join_job.id}")

    left = browser.post("/vms/web01/private-networks/#{network.id}/remove")
    left.status.should eq(302)
    left.location.should eq("/vms/web01/network")
    vm_flash(left).should contain("Taking web01 off backend")
    PrivateNetworkSpec.wait_idle
    Hotdish::PrivateNetworks::Repo.member?(network.id, vm.id).should be_nil
    host.nic_count("web01").should eq(0)
  end

  it "gives the network tab the other members and their addresses" do
    host = PrivateNetworkSpec.setup
    host.add_vm("web01")
    host.add_vm("db01")
    network = Hotdish::PrivateNetworks::Service.create(1_i64, "backend", PrivateNetworkSpec.actor)
    Hotdish::PrivateNetworks::Service.join(network, PrivateNetworkSpec.vm("web01"), PrivateNetworkSpec.actor)
    PrivateNetworkSpec.wait_idle
    db = PrivateNetworkSpec.vm("db01")
    Hotdish::PrivateNetworks::Service.join(network, db, PrivateNetworkSpec.actor)
    PrivateNetworkSpec.wait_idle
    address = Hotdish::PrivateNetworks::Repo.member?(network.id, db.id).not_nil!.address
    web01 = Hotdish::VMs::Repo.find_by_name!("web01")
    page = Hotdish::Web::Presenters::VmPage.new(web01, "network")
    Hotdish::Web::Presenters::VMPresenter.load_network(page, web01)
    page.private_networks.size.should eq(1)
    page.private_networks.first.peers.should eq([Hotdish::Web::Presenters::PrivatePeer.new("db01", address)])
  end

  it "explains why a stopped vm can't join" do
    host = PrivateNetworkSpec.setup
    host.add_vm("web01", running: false)
    PrivateNetworkSpec.vm("web01")
    network = Hotdish::PrivateNetworks::Service.create(1_i64, "backend", PrivateNetworkSpec.actor)
    reply = PrivateNetworkBrowser.session.post("/vms/web01/private-networks", [{"network_id", network.id.to_s}])
    reply.location.should eq("/vms/web01/network")
    vm_flash(reply).should contain("Start web01 first")
    host.nics.should be_empty
  end

  it "asks for a network when none is picked" do
    host = PrivateNetworkSpec.setup
    host.add_vm("web01")
    PrivateNetworkSpec.vm("web01")
    reply = PrivateNetworkBrowser.session.post("/vms/web01/private-networks", [{"network_id", ""}])
    vm_flash(reply).should contain("Pick a private network to join.")
  end

  it "joins, lists and leaves over the API" do
    host = PrivateNetworkSpec.setup
    host.add_vm("web01")
    vm = PrivateNetworkSpec.vm("web01")
    network = Hotdish::PrivateNetworks::Service.create(1_i64, "backend", PrivateNetworkSpec.actor)
    token = PrivateNetworkBrowser.token
    reply = token.post_json("/api/v1/vms/web01/private-networks", %({"network_id": #{network.id}}))
    reply.status.should eq(202)
    reply.json["job_id"].as_i64.should be > 0
    PrivateNetworkSpec.wait_idle
    listed = token.get("/api/v1/vms/web01/private-networks").json["private_networks"].as_a
    listed.size.should eq(1)
    listed.first["name"].as_s.should eq("backend")
    listed.first["interface"].as_s.should eq("hdpriv#{network.id}")
    listed.first["address"].as_s.should eq(Hotdish::PrivateNetworks::Repo.member?(network.id, vm.id).not_nil!.address)
    token.post_json("/api/v1/vms/web01/private-networks/#{network.id}/remove", "{}").status.should eq(202)
    PrivateNetworkSpec.wait_idle
    token.get("/api/v1/vms/web01/private-networks").json["private_networks"].as_a.should be_empty
    token.get("/api/v1/vms/nope/private-networks").status.should eq(404)
  end
end

describe "private network guest firewall" do
  it "lets the private card through ufw on join and takes the rule out on leave" do
    host = PrivateNetworkSpec.setup
    host.add_vm("web01")
    vm = PrivateNetworkSpec.vm("web01")
    network = Hotdish::PrivateNetworks::Service.create(1_i64, "backend", PrivateNetworkSpec.actor)
    Hotdish::PrivateNetworks::Service.join(network, vm, PrivateNetworkSpec.actor)
    PrivateNetworkSpec.wait_idle
    allow = host.commands.find { |command| command[1]? == "/bin/sh" && command.last == network.interface && command[3].includes?("ufw allow in on") }
    allow.should_not be_nil
    Hotdish::PrivateNetworks::Service.leave(network, vm, PrivateNetworkSpec.actor)
    PrivateNetworkSpec.wait_idle
    deny = host.commands.find { |command| command[1]? == "/bin/sh" && command.last == network.interface && command[3].includes?("ufw delete allow in on") }
    deny.should_not be_nil
  end

  it "uses the latest vm record when the job runs" do
    host = PrivateNetworkSpec.setup
    host.add_vm("web01")
    vm = PrivateNetworkSpec.vm("web01")
    network = Hotdish::PrivateNetworks::Service.create(1_i64, "backend", PrivateNetworkSpec.actor)
    job_id = Hotdish::Jobs.with_vm_lock(1_i64, "web01") do
      id = Hotdish::PrivateNetworks::Service.join(network, vm, PrivateNetworkSpec.actor)
      Hotdish.db.writer.exec("UPDATE vms SET status = 'deleting' WHERE id = ?", vm.id)
      id
    end
    PrivateNetworkSpec.wait_idle
    job = Hotdish::Jobs.find(job_id).not_nil!
    job.status.should eq("failed")
    job.error.to_s.should contain("isn't ready")
    host.nics.should be_empty
  end
end
