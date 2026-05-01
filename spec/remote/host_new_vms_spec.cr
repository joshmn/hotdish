require "./support/host_browser"

describe "the take new VMs switch on a host" do
  it "turns it off and on from the host page, shows it, and audits it" do
    browser = HostIntakeBrowser.session
    reply = browser.post("/hosts/1/new-vms", {"on" => "0"})
    reply.status.should eq(302)
    reply.headers["Location"].should start_with("/hosts/1?tab=settings")
    Hotdish::VMs::Intake.accepts?(1_i64).should be_false
    browser.get("/hosts").body.should contain("No new VMs")
    page = browser.get("/hosts/1?tab=settings").body
    page.should contain("No new VMs")
    page.should contain("Accept new VMs")
    page.should contain(%(<input type="hidden" name="on" value="1">))
    browser.post("/hosts/1/new-vms", {"on" => "1"}).status.should eq(302)
    Hotdish::VMs::Intake.accepts?(1_i64).should be_true
    browser.get("/hosts").body.should_not contain("No new VMs")
    rows = Hotdish.db.reader.query_all("SELECT actor, target, details FROM audit_log WHERE action = 'host.accepts_vms' ORDER BY id", as: {String, String, String})
    rows.size.should eq(2)
    rows.map { |row| JSON.parse(row[2])["on"].as_s }.should eq(["off", "on"])
    rows.first[0].should eq("admin")
    rows.first[1].should eq("host:local")
  end

  it "shows and changes it over the API" do
    browser = HostIntakeBrowser.token
    browser.get("/api/v1/hosts").json["hosts"][0]["accepts_new_vms"].as_bool.should be_true
    reply = browser.patch_json("/api/v1/hosts/local", %({"accepts_new_vms": false}))
    reply.status.should eq(200)
    reply.json["host"]["accepts_new_vms"].as_bool.should be_false
    browser.get("/api/v1/hosts").json["hosts"][0]["accepts_new_vms"].as_bool.should be_false
    browser.patch_json("/api/v1/hosts/1", %({"accepts_new_vms": "on"})).status.should eq(200)
    Hotdish::VMs::Intake.accepts?(1_i64).should be_true
    browser.patch_json("/api/v1/hosts/1", %({})).status.should eq(422)
    browser.patch_json("/api/v1/hosts/ghost", %({"accepts_new_vms": false})).status.should eq(404)
    HostIntakeBrowser.token("read").patch_json("/api/v1/hosts/1", %({"accepts_new_vms": false})).status.should eq(403)
    Hotdish::VMs::Intake.accepts?(1_i64).should be_true
  end
end
