require "./support/http"

class WebSetupHost < VMSpec::StubHost
  property discard : Bool = false

  def vm_features(name : String) : Hotdish::HostTypes::VmFeatures
    Hotdish::HostTypes::VmFeatures.new(discard: discard, running: true, pending_restart: discard)
  end

  def enable_vm_features(name : String) : Hotdish::HostTypes::VmFeatures
    @discard = true
    vm_features(name)
  end
end

private def setup_page(features : Hotdish::HostTypes::VmFeatures?, error : String? = nil) : Hotdish::Web::VmPage
  page = Hotdish::Web::VmPage.new(WebSpec.vm(locked: false), "settings")
  page.section = "setup"
  page.host_name = "local"
  page.image_name = "ubuntu-24.04"
  page.state = "running"
  page.features = features
  page.features_error = error
  page
end

describe "vm setup on the settings tab" do
  it "offers to turn on what an older VM is missing and says nothing restarts" do
    html = WebSpec.render_vm_show(setup_page(Hotdish::HostTypes::VmFeatures.new(discard: false, running: true)))
    html.should contain(%(id="vm-setup"))
    html.should contain("Give freed disk space back to the host")
    html.should contain(%(action="/vms/web01/features"))
    html.should contain("doesn't restart it")
    html.should contain("A reboot isn't enough.")
  end

  it "says it's waiting for a full stop and start" do
    html = WebSpec.render_vm_show(setup_page(Hotdish::HostTypes::VmFeatures.new(discard: true, rng: true, cpu_weight: true, crash_recovery: true, running: true, pending_restart: true)))
    html.should contain("waiting for web01 to be fully stopped and started")
    html.should_not contain(%(action="/vms/web01/features"))
  end

  it "shows why it couldn't check" do
    html = WebSpec.render_vm_show(setup_page(nil, "Update rack first, its agent is too old to change how VMs are set up."))
    html.should contain("its agent is too old")
  end

  it "turns features on from the form and over the API" do
    host = WebSetupHost.new
    VMSpec.setup(host)
    VMSpec.seed_pool
    WebHttp.vm("web01")
    reply = WebBrowser.session.post("/vms/web01/features", {"tab" => "settings"})
    reply.status.should eq(302)
    reply.location.should eq("/vms/web01?tab=settings&section=setup#vm-setup")
    host.discard.should be_true
    api = WebBrowser.token.post_json("/api/v1/vms/web01/features", "{}")
    api.status.should eq(200)
    api.json["features"]["discard"].as_bool.should be_true
    api.json["restart_needed"].as_bool.should be_true
    WebBrowser.token.get("/api/v1/vms/web01/features").json["features"]["discard"].as_bool.should be_true
  end
end
