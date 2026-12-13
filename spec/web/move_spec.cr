require "./support/http"
require "base64"
require "../../src/hotdish/fake_host"

private def move_pem(text : String) : String
  "-----BEGIN CERTIFICATE-----\n#{Base64.strict_encode(text)}\n-----END CERTIFICATE-----\n"
end

private def move_setup : {Hotdish::FakeHost, Hotdish::FakeHost}
  WebHttp.setup
  source = Hotdish::FakeHost.new(1_i64, "local", 0.0, 1)
  target = Hotdish::FakeHost.new(2_i64, "rack", 0.0, 2)
  Hotdish::Hosts.clear
  Hotdish::Hosts.register(source)
  Hotdish::Hosts.register(target)
  Hotdish::Hosts.register(Hotdish::FakeHost.new(3_i64, "closed", 0.0, 3))
  Hotdish.db.writer.exec("INSERT INTO hosts (id, name, kind, status, address) VALUES (2, 'rack', 'remote', 'online', '198.51.100.20')")
  Hotdish.db.writer.exec("INSERT INTO hosts (id, name, kind, status, accepts_new_vms) VALUES (3, 'closed', 'remote', 'online', 0)")
  VMSpec.seed_pool(2_i64, "10.0.1.0/28", "10.0.1.1")
  Hotdish::VMs::Move.issue_keys = -> { Hotdish::VMs::Move::Credentials.new(move_pem("ca"), move_pem("server"), "k", move_pem("client"), "k") }
  Hotdish::VMs::Move.poll_interval = 5.milliseconds
  Hotdish::VMs::Move.wait_seconds = 2
  Hotdish::VMs::Move.connect_seconds = 2
  Hotdish::VMs::Move.probe_seconds = 1
  {source, target}
end

private def move_vm(name : String = "app1") : Hotdish::VMs::VM
  vm, _ = Hotdish::VMs::Service.create(VMSpec.params(name, host_id: 1_i64, protect: false), VMSpec.actor)
  VMSpec.wait_idle
  Hotdish::VMs::Repo.find!(vm.id)
end

private def start_moving(vm : Hotdish::VMs::VM) : Int64
  Hotdish.db.writer.exec("INSERT INTO vm_moves (vm_id, vm_name, source_host_id, target_host_id) VALUES (?, ?, 1, 2)", vm.id, vm.name).last_insert_id
end

describe "vm move views" do
  it "links to the move page from the settings tab" do
    page = Hotdish::Web::Presenters::VmPage.new(WebSpec.vm(locked: false), "settings")
    page.section = "manage"
    page.host_name = "local"
    page.state = "running"
    html = WebSpec.render_vm_show(page)
    html.should contain("Move to another host")
    html.should contain(%(href="/vms/web01/move">Move web01</a>))
  end

  it "shows a moving vm as moving and hides the power buttons" do
    page = Hotdish::Web::Presenters::VmPage.new(WebSpec.vm(locked: false))
    page.host_name = "local"
    page.state = "moving"
    page.moving_to = "rack"
    html = WebSpec.render_vm_show(page)
    html.should contain("Moving to rack. Power controls are back once the move finishes.")
    html.should contain(%(data-vm-status="moving"))
    html.should_not contain(%(action="/vms/web01/stop"))
    html.should contain("bg-primary")
  end
end

describe "vm move routes" do
  it "lists servers with a plain reason, then checks one and explains the move" do
    move_setup
    move_vm
    browser = WebBrowser.session
    reply = browser.get("/vms/app1/move")
    reply.status.should eq(200)
    reply.body.should contain("Pick a host")
    reply.body.should contain("rack")
    reply.body.should contain("closed isn&#39;t taking new VMs")
    reply.body.should contain(%(name="to" id="move_to_2" value="2"))
    reply = browser.get("/vms/app1/move?to=2")
    reply.status.should eq(200)
    reply.body.should contain("Moving to rack")
    reply.body.should contain("Changes to <span class=\"font-monospace\">10.0.1.2</span>")
    reply.body.should contain("measured between the two hosts just now")
    reply.body.should contain(%(id="modal_move_vm"))
    reply.body.should contain(%(name="force_off" value="true"))
    reply.body.should contain(%(data-confirm-name="app1"))
    reply.body.scan(/<form [^>]*method="post"/).size.should eq(reply.body.scan(/name="_csrf"/).size)
  end

  it "moves the vm to the address you pick" do
    move_setup
    vm = move_vm
    browser = WebBrowser.session
    reply = browser.get("/vms/app1/move?to=2")
    reply.body.should contain("10.0.1.7 (10.0.1.0/28)")
    reply = browser.get("/vms/app1/move?to=2&address_mode=pick&address=10.0.1.7")
    reply.status.should eq(200)
    reply.body.should contain(%(name="address" value="10.0.1.7"))
    reply.body.should contain(%(to=2&amp;address=10.0.1.7#check))
    reply = browser.get("/vms/app1/move?to=2&address_mode=auto&address=10.0.1.7")
    reply.body.should contain(%(name="address" value="10.0.1.2"))
    Hotdish::VMs::IpPool.reserve(2_i64, vm.id, "10.0.1.7")
    browser.get("/vms/app1/move?to=2&address_mode=pick&address=10.0.1.7").body.should contain("10.0.1.7 is already in use on rack")
  end

  it "shows what blocks the move and leaves out the confirm form" do
    source, target = move_setup
    move_vm
    source.create_snapshot("app1", "hd-20261201T000000Z", "before")
    target.unsupported = Set{Hotdish::HostTypes::MOVE_DISKS_FEATURE}
    reply = WebBrowser.session.get("/vms/app1/move?to=2")
    reply.status.should eq(200)
    reply.body.should contain("Update rack first, its agent is too old to move a VM with extra disks or snapshots. app1 has 1 snapshot.")
    reply.body.should_not contain(%(id="modal_move_vm"))
  end

  it "lists the disks and snapshots that come along" do
    source, _ = move_setup
    vm = move_vm
    Hotdish::VMs::Disks.add(vm, "data", 10_i64, VMSpec.actor)
    VMSpec.wait_idle
    source.create_snapshot("app1", "hd-20261201T000000Z", "before")
    reply = WebBrowser.session.get("/vms/app1/move?to=2")
    reply.status.should eq(200)
    reply.body.should contain("Main disk")
    reply.body.should contain("data <span class=\"text-body-secondary\">(<span class=\"font-monospace\">vdb</span>")
    reply.body.should contain("in 2 files")
    reply.body.should contain("1 comes along")
    reply.body.should contain("Its snapshot comes along.")
    reply.body.should_not contain("network_by_hand")
  end

  it "asks for consent when the new address has to be set by hand" do
    move_setup
    vm = move_vm
    Hotdish.db.writer.exec("UPDATE vms SET image_id = (SELECT id FROM images WHERE name = 'iso') WHERE id = ?", vm.id)
    reply = WebBrowser.session.get("/vms/app1/move?to=2")
    reply.body.should contain("Set by hand from the Console")
    reply.body.should contain(%(name="network_by_hand" value="true" required))
    reply.body.should contain("Gateway <span class=\"font-monospace\">10.0.1.1</span>")
    refused = WebBrowser.token.post_json("/api/v1/vms/app1/move", %({"host": "rack", "confirm_name": "app1"}))
    refused.status.should eq(422)
    refused.json["error"].as_s.should contain("set the address from its Console")
  end

  it "starts the move from the form and sends the browser to the job" do
    _, target = move_setup
    vm = move_vm
    reply = WebBrowser.session.post("/vms/app1/move", {"host_id" => "2", "address" => "10.0.1.2", "confirm_name" => "app1"})
    reply.status.should eq(302)
    reply.location.to_s.should start_with("/jobs/")
    VMSpec.wait_idle
    Hotdish::VMs::Repo.find!(vm.id).host_id.should eq(2)
    target.domain("app1").should_not be_nil
  end

  it "lists, checks and starts a move over the api" do
    move_setup
    vm = move_vm
    token = WebBrowser.token
    listed = token.get("/api/v1/vms/app1/move")
    listed.status.should eq(200)
    names = listed.json["destinations"].as_a.map { |entry| {entry["name"].as_s, entry["usable"].as_bool} }
    names.should eq([{"closed", false}, {"rack", true}])
    check = token.get("/api/v1/vms/app1/move/check?host=rack&probe=false")
    check.status.should eq(200)
    check.json["plan"]["address"].as_s.should eq("10.0.1.2")
    check.json["plan"]["problems"].as_a.should be_empty
    check.json["plan"]["measured"].as_bool.should be_false
    wrong = token.post_json("/api/v1/vms/app1/move", %({"host": "rack", "confirm_name": "nope"}))
    wrong.status.should eq(422)
    reply = token.post_json("/api/v1/vms/app1/move", %({"host": "rack", "confirm_name": "app1"}))
    reply.status.should eq(202)
    reply.json["job_id"].as_i64.should be > 0
    VMSpec.wait_idle
    Hotdish::VMs::Repo.find!(vm.id).ip_address.should eq("10.0.1.2")
  end

  it "reports a moving vm as moving in the vm list" do
    move_setup
    vm = move_vm
    start_moving(vm)
    reply = WebBrowser.token.get("/api/v1/vms")
    entry = reply.json["vms"].as_a.find { |row| row["name"] == "app1" }.not_nil!
    entry["state"].as_s.should eq("moving")
    entry["status"].as_s.should eq("moving")
    already = WebBrowser.token.get("/api/v1/vms/app1/move/check?host=rack&probe=false")
    already.json["plan"]["problems"].as_a.map(&.as_s).should contain("app1 is already moving")
  end
end
