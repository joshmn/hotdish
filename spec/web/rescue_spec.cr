require "./support/http"
require "../../src/hotdish/web/routes/rescue"

Hotdish::Web::Routes::Rescue.draw

class WebRescueHost < VMSpec::StubHost
  def rescue_enter(name : String, spec : RescueSpec, reporter : Hotdish::Jobs::Reporter) : String
    add_domain(name, DomainState::Running)
    "<domain><name>#{name}</name></domain>"
  end

  def rescue_leave(name : String, domain_xml : String?, start : Bool, reporter : Hotdish::Jobs::Reporter) : Nil
  end
end

private def rescue_setup : WebRescueHost
  host = VMSpec.setup(WebRescueHost.new)
  VMSpec.seed_pool
  WebHttp.vm("web01")
  host.add_domain("web01", Hotdish::HostTypes::DomainState::Running)
  host
end

private def in_rescue : Hotdish::VMs::VM
  vm = Hotdish::VMs::Repo.find_by_name!("web01")
  Hotdish::VMs::Rescue.enter(vm, true, VMSpec.actor)
  VMSpec.wait_idle
  Hotdish::VMs::Repo.find_by_name!("web01")
end

describe "rescue on the web" do
  it "offers rescue on the protect tab and says what will happen" do
    rescue_setup
    body = WebBrowser.session.get("/vms/web01?tab=protect").body
    body.should contain("Boot into rescue")
    body.should contain("id=\"modal_rescue\"")
    body.should contain("attach web01's own disk to it as <span class=\"font-monospace\">/dev/vdb</span>, without changing anything on it")
    body.should contain("name=\"stop\" value=\"true\" required")
    body.should contain("Shut web01 down for this")
  end

  it "won't start without the go-ahead to shut a running vm down" do
    rescue_setup
    browser = WebBrowser.session
    reply = browser.post("/vms/web01/rescue", {} of String => String)
    reply.status.should eq(302)
    Hotdish::VMs::Repo.find_by_name!("web01").status.should eq("ready")
    api = WebBrowser.token.post_json("/api/v1/vms/web01/rescue", "{}")
    api.status.should eq(422)
    api.json["error"].as_s.should contain("web01 is running")
  end

  it "boots into rescue and shows the steps, the password and the disk" do
    rescue_setup
    browser = WebBrowser.session
    reply = browser.post("/vms/web01/rescue", {"stop" => "true"})
    reply.status.should eq(302)
    reply.location.to_s.should eq("/vms/web01?tab=protect#rescue")
    VMSpec.wait_idle
    password = Hotdish::VMs::Rescue.password(Hotdish::VMs::Repo.find_by_name!("web01").id).not_nil!
    body = browser.get("/vms/web01?tab=protect").body
    body.should contain("Rescue mode")
    body.should contain(password)
    body.should contain("sudo mount /dev/vdb1 /mnt")
    body.should contain("Leave rescue")
    body.should contain("Boot the rescue system again")
    body.should contain("/vms/web01/terminal?mode=serial")
    body.should contain("<span class=\"dot bg-primary\"></span>Rescue")
    body.should_not contain(">Power</h2>")
    browser.get("/vms/web01?tab=protect").body.should contain("web01 is in rescue mode, so backups and snapshots are paused until you leave rescue.")
    browser.get("/vms/web01").body.should contain(%(href="/vms/web01?tab=protect#rescue"))
  end

  it "answers the rescue state over the api and leaves through it" do
    rescue_setup
    vm = in_rescue
    api = WebBrowser.token
    info = api.get("/api/v1/vms/web01/rescue").json["rescue"]
    info["active"].as_bool.should be_true
    info["phase"].as_s.should eq("ready")
    info["disk"].as_s.should eq("/dev/vdb")
    info["partition"].as_s.should eq("/dev/vdb1")
    info["filesystem"].as_s.should eq("ext4")
    info["mount"].as_s.should eq("sudo mount /dev/vdb1 /mnt")
    info["password"].as_s.should eq(Hotdish::VMs::Rescue.password(vm.id))
    api.get("/api/v1/vms/web01").json["vm"]["status"].as_s.should eq("rescue")
    api.get("/api/v1/vms/web01").json["vm"]["rescue"]["phase"].as_s.should eq("ready")
    reply = api.post_json("/api/v1/vms/web01/rescue/leave", "{}")
    reply.status.should eq(202)
    VMSpec.wait_idle
    Hotdish::VMs::Repo.find_by_name!("web01").status.should eq("ready")
    api.get("/api/v1/vms/web01/rescue").json["rescue"]["active"].as_bool.should be_false
  end

  it "refuses power buttons in rescue with the reason" do
    rescue_setup
    in_rescue
    reply = WebBrowser.token.post_json("/api/v1/vms/web01/stop", "{}")
    reply.status.should eq(409)
    reply.json["error"].as_s.should eq("web01 is in rescue mode. Leave rescue mode first")
  end

  it "shows the XFS steps and SELinux relabeling for a Rocky Linux VM" do
    rescue_setup
    Hotdish.db.writer.exec("UPDATE vms SET image_id = (SELECT id FROM images WHERE name = 'rocky-9'), username = 'rocky' WHERE name = 'web01'")
    in_rescue
    body = WebBrowser.session.get("/vms/web01?tab=protect").body
    body.should contain("sudo mount /dev/vdb4 /mnt")
    body.should contain("Rocky Linux 9 keeps its system on <span class=\"font-monospace\">/dev/vdb4</span>, the biggest partition, as XFS.")
    body.should contain("sudo vgchange -ay")
    body.should contain("sudo touch /mnt/.autorelabel")
    body.should contain("sudo xfs_repair /dev/vdb4")
    body.should contain("sudo mount /dev/vdb3 /mnt/boot")
    body.should_not contain("sudo mount /dev/vdb1 /mnt")
    WebBrowser.token.get("/api/v1/vms/web01/rescue").json["rescue"]["mount"].as_s.should eq("sudo mount /dev/vdb4 /mnt")
  end

  it "turns rescue off for a Windows install and says why" do
    rescue_setup
    vm = Hotdish::VMs::Repo.find_by_name!("web01")
    Hotdish.db.writer.exec("UPDATE vms SET image_id = (SELECT id FROM images WHERE name = 'iso'), username = '' WHERE id = ?", vm.id)
    Hotdish.db.writer.exec("INSERT INTO vm_iso_installs (vm_id, iso_id, iso_name, firmware, windows, tpm, osinfo) VALUES (?, NULL, 'win.iso', 'uefi', 1, 1, 'win11')", vm.id)
    body = WebBrowser.session.get("/vms/web01?tab=protect").body
    body.should contain(%(<button class="btn btn-outline-secondary" type="button" disabled>Boot the rescue system</button>))
    body.should contain("web01 runs Windows, and the rescue system is Linux, which can&#39;t repair a Windows disk.")
    body.should_not contain(%(id="modal_rescue"))
    reply = WebBrowser.token.post_json("/api/v1/vms/web01/rescue", %({"stop": true}))
    reply.status.should eq(422)
    reply.json["error"].as_s.should contain("runs Windows")
  end
end
