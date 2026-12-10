require "./support/all"
require "./support/browser"

alias PNRoutesService = Hotdish::PrivateNetworks::Service
alias PNRoutesRepo = Hotdish::PrivateNetworks::Repo

def pn_table_counts : Hash(String, Int64)
  tables = Hotdish.db.reader.query_all("SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' AND name NOT LIKE 'schema%'", as: String)
  tables.to_h { |table| {table, Hotdish.db.reader.query_one("SELECT COUNT(*) FROM #{table}", as: Int64)} }
end

def pn_flash(reply : PrivateNetworkBrowser::Reply) : String
  cookie = reply.headers.get?("Set-Cookie").try(&.find(&.starts_with?("hotdish_flash="))) || ""
  URI.decode_www_form(cookie.split(";").first.sub("hotdish_flash=", ""))
end

describe "private network routes" do
  it "refuses a create without a CSRF token" do
    PrivateNetworkSpec.setup
    browser = PrivateNetworkBrowser.session
    browser.post("/network/private", [{"name", "backend"}, {"host_id", "1"}], with_csrf: false).status.should eq(403)
    PNRoutesRepo.all.should be_empty
    reply = browser.post("/network/private", [{"name", "backend"}, {"host_id", "1"}])
    reply.status.should eq(302)
    network = PNRoutesRepo.all.first
    network.name.should eq("backend")
    reply.location.should eq("/network/private/#{network.id}")
  end

  it "refuses a read token's writes" do
    PrivateNetworkSpec.setup
    reader = PrivateNetworkBrowser.token("read")
    reader.get("/api/v1/private-networks").status.should eq(200)
    reader.post_json("/api/v1/private-networks", %({"host_id": 1, "name": "backend"})).status.should eq(403)
    PNRoutesRepo.all.should be_empty
  end

  it "shows the empty state and a clear error for a bad name" do
    PrivateNetworkSpec.setup
    browser = PrivateNetworkBrowser.session
    page = browser.get("/network/private")
    page.status.should eq(200)
    page.body.should contain("A private network gives VMs on the same host private addresses to reach each other on.")
    page.body.should contain("To connect VMs on different hosts, use Tailscale.")
    page.body.should contain("No private networks yet.")
    page.body.should contain(%(aria-label="Network sections"))
    page.body.should contain(%(data-bs-target="#new_network"))
    page.body.should contain(%(action="/network/private"))
    bad = browser.post("/network/private", [{"name", "9lives"}, {"host_id", "1"}])
    bad.status.should eq(422)
    bad.body.should contain("starts with a letter")
    bad.body.should contain("9lives")
  end

  it "does not write anything on GET" do
    host = PrivateNetworkSpec.setup
    host.add_vm("web01")
    vm = PrivateNetworkSpec.vm("web01")
    PrivateNetworkSpec.vm("web02")
    network = PNRoutesService.create(1_i64, "backend", PrivateNetworkSpec.actor)
    PNRoutesService.join(network, vm, PrivateNetworkSpec.actor)
    PrivateNetworkSpec.wait_idle
    browser = PrivateNetworkBrowser.session
    token = PrivateNetworkBrowser.token("read")
    before = pn_table_counts
    commands = host.commands.size
    nics = host.nics.dup
    ["/network/private", "/network/private/#{network.id}", "/network/private/9999"].each { |path| browser.get(path) }
    ["/api/v1/private-networks", "/api/v1/private-networks/#{network.id}"].each { |path| token.get(path).status.should eq(200) }
    pn_table_counts.should eq(before)
    host.commands.size.should eq(commands)
    host.nics.should eq(nics)
  end

  it "lists members and offers only the other VMs" do
    host = PrivateNetworkSpec.setup
    host.add_vm("web01")
    host.add_vm("web02")
    host.add_vm("old01", running: false)
    network = PNRoutesService.create(1_i64, "backend", PrivateNetworkSpec.actor)
    PNRoutesService.join(network, PrivateNetworkSpec.vm("web01"), PrivateNetworkSpec.actor)
    PrivateNetworkSpec.vm("web02")
    PrivateNetworkSpec.vm("old01")
    PrivateNetworkSpec.wait_idle
    page = PrivateNetworkBrowser.session.get("/network/private/#{network.id}")
    page.status.should eq(200)
    page.body.should contain("#{network.base}.10")
    page.body.should contain(%(value="#{Hotdish::VMs::Repo.find_by_name!("web02").id}"))
    page.body.should_not contain(%(value="#{Hotdish::VMs::Repo.find_by_name!("web01").id}"))
    page.body.should match(/old01 <span class="text-body-secondary">\(stopped/)
    page.body.should contain("A VM has to be running to join")
    page.body.should contain("Add a second VM and the two can reach each other")
    page.body.should contain(%(data-bs-target="#modal_remove_private_member_0"))
    page.body.should contain(%(action="/network/private/#{network.id}/members/web01/remove"))
    page.body.should contain(%(web01 loses the address <span class="font-monospace">#{network.base}.10</span>))
    page.body.should contain(network.cidr)
    page.body.should contain(network.bridge)
    page.body.should contain(network.interface)
    PrivateNetworkBrowser.session.get("/network/private/9999").status.should eq(404)
  end

  it "shows how members reach each other" do
    host = PrivateNetworkSpec.setup
    host.add_vm("app01")
    host.add_vm("db01")
    network = PNRoutesService.create(1_i64, "backend", PrivateNetworkSpec.actor)
    PNRoutesService.join(network, PrivateNetworkSpec.vm("app01"), PrivateNetworkSpec.actor)
    PrivateNetworkSpec.wait_idle
    PNRoutesService.join(network, PrivateNetworkSpec.vm("db01"), PrivateNetworkSpec.actor)
    PrivateNetworkSpec.wait_idle
    page = PrivateNetworkBrowser.session.get("/network/private/#{network.id}")
    db = PNRoutesRepo.members(network.id).find! { |member| member.vm_id == Hotdish::VMs::Repo.find_by_name!("db01").id }
    page.body.should contain(%(app01 can reach db01 at <span class="font-monospace">#{db.address}</span>))
    page.body.should contain("Every VM on pv1 is already on this network.")
  end

  it "points to creating a VM when the host has none" do
    PrivateNetworkSpec.setup
    network = PNRoutesService.create(1_i64, "backend", PrivateNetworkSpec.actor)
    page = PrivateNetworkBrowser.session.get("/network/private/#{network.id}")
    page.body.should contain("No VMs on this network yet.")
    page.body.should contain("starting at <span class=\"font-monospace\">#{network.base}.10</span>")
    page.body.should contain(%(pv1 has no VMs yet. <a href="/vms/new">Create one</a>))
    page.body.should contain("No VMs are on it, so no VM changes.")
  end

  it "queues one join per ticked VM and names the jobs" do
    host = PrivateNetworkSpec.setup
    host.add_vm("web01")
    host.add_vm("web02")
    web01 = PrivateNetworkSpec.vm("web01")
    web02 = PrivateNetworkSpec.vm("web02")
    network = PNRoutesService.create(1_i64, "backend", PrivateNetworkSpec.actor)
    browser = PrivateNetworkBrowser.session
    empty = browser.post("/network/private/#{network.id}/members")
    empty.status.should eq(302)
    pn_flash(empty).should contain("Tick at least one VM")
    reply = browser.post("/network/private/#{network.id}/members", [{"vm_ids[]", web01.id.to_s}, {"vm_ids[]", web02.id.to_s}])
    reply.status.should eq(302)
    reply.location.should eq("/network/private/#{network.id}")
    flash = pn_flash(reply)
    flash.should contain("web01 (job")
    flash.should contain("web02 (job")
    PrivateNetworkSpec.wait_idle
    PNRoutesRepo.members(network.id).size.should eq(2)
  end

  it "reports a refused VM in the flash instead of failing the whole request" do
    host = PrivateNetworkSpec.setup
    host.add_vm("web01")
    host.add_vm("old01", running: false)
    web01 = PrivateNetworkSpec.vm("web01")
    old01 = PrivateNetworkSpec.vm("old01")
    network = PNRoutesService.create(1_i64, "backend", PrivateNetworkSpec.actor)
    reply = PrivateNetworkBrowser.session.post("/network/private/#{network.id}/members", [{"vm_ids[]", web01.id.to_s}, {"vm_ids[]", old01.id.to_s}])
    reply.status.should eq(302)
    flash = pn_flash(reply)
    flash.should contain("Start old01 first")
    flash.should contain("web01 (job")
    PrivateNetworkSpec.wait_idle
    PNRoutesRepo.members(network.id).map(&.vm_id).should eq([web01.id])
  end

  it "removes a member" do
    host = PrivateNetworkSpec.setup
    host.add_vm("web01")
    vm = PrivateNetworkSpec.vm("web01")
    network = PNRoutesService.create(1_i64, "backend", PrivateNetworkSpec.actor)
    PNRoutesService.join(network, vm, PrivateNetworkSpec.actor)
    PrivateNetworkSpec.wait_idle
    browser = PrivateNetworkBrowser.session
    browser.post("/network/private/#{network.id}/members/web01/remove", with_csrf: false).status.should eq(403)
    PNRoutesRepo.members(network.id).size.should eq(1)
    browser.post("/network/private/#{network.id}/members/web01/remove").status.should eq(302)
    PrivateNetworkSpec.wait_idle
    PNRoutesRepo.members(network.id).should be_empty
  end

  it "needs the typed name to delete and the server checks it" do
    host = PrivateNetworkSpec.setup
    host.add_vm("web01")
    vm = PrivateNetworkSpec.vm("web01")
    network = PNRoutesService.create(1_i64, "backend", PrivateNetworkSpec.actor)
    PNRoutesService.join(network, vm, PrivateNetworkSpec.actor)
    PrivateNetworkSpec.wait_idle
    browser = PrivateNetworkBrowser.session
    page = browser.get("/network/private/#{network.id}")
    page.body.should contain(%(data-confirm-name="backend"))

    browser.post("/network/private/#{network.id}/delete", with_csrf: false).status.should eq(403)
    wrong = browser.post("/network/private/#{network.id}/delete", [{"confirm_name", "nope"}])
    wrong.status.should eq(302)
    pn_flash(wrong).should contain("didn't match")
    browser.post("/network/private/#{network.id}/delete").status.should eq(302)
    api = PrivateNetworkBrowser.token
    api.post_json("/api/v1/private-networks/#{network.id}/delete", %({"confirm_name": "nope"})).status.should eq(422)
    api.post_json("/api/v1/private-networks/#{network.id}/delete", %({"name": "backend"})).status.should eq(422)
    PrivateNetworkSpec.wait_idle
    PNRoutesRepo.find?(network.id).should_not be_nil
    Hotdish::Jobs.recent.map(&.kind).should_not contain("private_network.delete")

    right = browser.post("/network/private/#{network.id}/delete", [{"confirm_name", "backend"}])
    right.status.should eq(302)
    right.location.should eq("/network/private")
    PrivateNetworkSpec.wait_idle
    PNRoutesRepo.find?(network.id).should be_nil
    host.nics.should be_empty
  end

  it "accepts string host IDs and refuses other JSON scalar types" do
    PrivateNetworkSpec.setup
    api = PrivateNetworkBrowser.token
    invalid = api.post_json("/api/v1/private-networks", %({"host_id": true, "name": "invalid"}))
    invalid.status.should eq(422)
    invalid.json["error"].as_s.should eq("host_id must be a number")
    PNRoutesRepo.all.should be_empty

    created = api.post_json("/api/v1/private-networks", %({"host_id": " 1 ", "name": "backend"}))
    created.status.should eq(201)
    created.json["private_network"]["host_id"].as_i64.should eq(1_i64)
  end

  it "mirrors everything over the JSON API" do
    host = PrivateNetworkSpec.setup(second_host: true)
    host.add_vm("web01")
    web01 = PrivateNetworkSpec.vm("web01")
    PrivateNetworkSpec.vm("far01", 2_i64)
    api = PrivateNetworkBrowser.token
    api.post_json("/api/v1/private-networks", %({"host_id": 1, "name": "Bad Name"})).status.should eq(422)
    created = api.post_json("/api/v1/private-networks", %({"host_id": 1, "name": "backend"}))
    created.status.should eq(201)
    id = created.json["private_network"]["id"].as_i64
    created.json["private_network"]["host"].as_s.should eq("pv1")

    refused = api.post_json("/api/v1/private-networks/#{id}/members", %({"vms": ["far01"]}))
    refused.status.should eq(409)
    refused.json["error"].as_s.should contain("Tailscale")

    queued = api.post_json("/api/v1/private-networks/#{id}/members", %({"vm_ids": [#{web01.id}]}))
    queued.status.should eq(202)
    queued.json["jobs"][0]["vm"].as_s.should eq("web01")
    PrivateNetworkSpec.wait_idle
    shown = api.get("/api/v1/private-networks/#{id}")
    shown.json["private_network"]["members"][0]["address"].as_s.should end_with(".10")
    api.get("/api/v1/private-networks").json["private_networks"].as_a.size.should eq(1)
    api.get("/api/v1/private-networks/9999").status.should eq(404)

    left = api.post_json("/api/v1/private-networks/#{id}/members/web01/remove", "{}")
    left.status.should eq(200)
    PrivateNetworkSpec.wait_idle
    api.post_json("/api/v1/private-networks/#{id}/delete", %({"confirm_name": "backend"})).status.should eq(200)
    PrivateNetworkSpec.wait_idle
    api.get("/api/v1/private-networks").json["private_networks"].as_a.should be_empty
  end
end
