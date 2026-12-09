require "./support/host_browser"

describe "a host's new VM defaults" do
  it "saves the CPU model and memory setting from the host page, shows them, and audits them" do
    browser = HostIntakeBrowser.session
    Hotdish::VMs::HostDefaults.cpu_mode(1_i64).should eq("host-model")
    Hotdish::VMs::HostDefaults.return_memory?(1_i64).should be_true
    reply = browser.post("/hosts/1/vm-defaults", {"cpu_mode" => "host-passthrough"})
    reply.status.should eq(302)
    reply.headers["Location"].should start_with("/hosts/1/settings")
    Hotdish::VMs::HostDefaults.cpu_mode(1_i64).should eq("host-passthrough")
    Hotdish::VMs::HostDefaults.return_memory?(1_i64).should be_false
    page = browser.get("/hosts/1/settings").body
    page.should contain("New VM defaults")
    page.should contain(%(<option value="host-passthrough" selected>))
    page.should_not contain(%(id="host_return_memory" name="return_memory" value="true" checked))
    browser.post("/hosts/1/vm-defaults", {"cpu_mode" => "", "return_memory" => "true"}).status.should eq(302)
    Hotdish::VMs::HostDefaults.cpu_mode_override(1_i64).should be_nil
    Hotdish::VMs::HostDefaults.return_memory?(1_i64).should be_true
    browser.post("/hosts/1/vm-defaults", {"cpu_mode" => "max", "return_memory" => "true"}).status.should eq(302)
    Hotdish::VMs::HostDefaults.cpu_mode_override(1_i64).should be_nil
    actions = Hotdish.db.reader.query_all("SELECT action, details FROM audit_log WHERE action IN ('host.cpu_mode', 'host.return_memory') ORDER BY id", as: {String, String})
    actions.map(&.[0]).should eq(["host.cpu_mode", "host.return_memory", "host.cpu_mode", "host.return_memory"])
    JSON.parse(actions[2][1])["cpu_mode"].as_s.should eq("default")
  end

  it "follows the Defaults page until the host picks its own CPU model" do
    HostIntakeBrowser.session
    Hotdish::Settings.set("vm.cpu_mode", "host-passthrough")
    Hotdish::VMs::HostDefaults.cpu_mode(1_i64).should eq("host-passthrough")
    Hotdish::VMs::HostDefaults.set_cpu_mode(1_i64, "host-model", Hotdish::Audit::Actor.system)
    Hotdish::VMs::HostDefaults.cpu_mode(1_i64).should eq("host-model")
    snapshot = JSON.parse(Hotdish::VMs::CreatedWith.snapshot(1_i64))
    snapshot["vm.cpu_mode"].as_s.should eq("host-model")
    snapshot["host.return_memory"].as_s.should eq("true")
    JSON.parse(Hotdish::VMs::CreatedWith.snapshot)["host.return_memory"]?.should be_nil
  end

  it "shows and changes them over the API" do
    browser = HostIntakeBrowser.token
    host = browser.get("/api/v1/hosts").json["hosts"][0]
    host["return_memory"].as_bool.should be_true
    host["cpu_mode"].raw.should be_nil
    reply = browser.patch_json("/api/v1/hosts/local", %({"return_memory": false, "cpu_mode": "host-passthrough"}))
    reply.status.should eq(200)
    reply.json["host"]["return_memory"].as_bool.should be_false
    reply.json["host"]["cpu_mode"].as_s.should eq("host-passthrough")
    browser.patch_json("/api/v1/hosts/local", %({"cpu_mode": ""})).json["host"]["cpu_mode"].raw.should be_nil
    browser.patch_json("/api/v1/hosts/local", %({"cpu_mode": "max"})).status.should eq(422)
    Hotdish::VMs::HostDefaults.cpu_mode_override(1_i64).should be_nil
  end

  it "shows the usage strip and the VMs table on the host's overview" do
    browser = HostIntakeBrowser.session
    page = browser.get("/hosts/1").body
    page.should contain(%(aria-label="Usage"))
    page.should contain(">VMs on this host <")
    page.should_not contain("What the VMs use")
    page.should_not contain("Where the memory goes")
  end
end
