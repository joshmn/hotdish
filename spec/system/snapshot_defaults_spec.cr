require "../auth/route_support"

private def snapshot_form(browser : RouteBrowser, extra : Hash(String, String) = {} of String => String) : Hash(String, String)
  form = {"_csrf" => browser.csrf}
  card = Hotdish::Web::Forms::DefaultsForm.snapshots_card
  Hotdish::Web::Forms::SettingsForm.current_values(card.fields).each do |key, value|
    field = card.fields.find { |candidate| candidate.key == key }.as(Hotdish::Web::Forms::SettingsForm::Field)
    next if field.kind == "bool" && value != "true"
    form[key] = value
  end
  extra.each { |key, value| value == "unset" ? form.delete(key) : (form[key] = value) }
  form
end

describe "snapshot defaults" do
  it "has its own tab with the schedule off by default and the honest notes" do
    browser = signed_in_browser
    browser.get("/system/defaults").body.should contain("Automatic snapshots")
    page = browser.get("/system/defaults/snapshots").body
    page.should contain(%(href="/system/defaults/snapshots"))
    page.should contain(">Snapshots<")
    page.should contain("Snapshots live on the same host as the VM.")
    page.should contain("Snapshots go along when a VM moves to another host.")
    page.should contain("Taking or deleting a snapshot makes the next backup a full one.")
    page.should match(/<option value="off" selected>Off<\/option>/)
    Hotdish::Snapshots::Policy.defaults.off?.should be_true
  end

  it "saves a schedule and audits it" do
    browser = signed_in_browser
    reply = browser.post("/system/defaults/snapshots", snapshot_form(browser, {"snapshot.frequency" => "hourly", "snapshot.minute" => "15", "snapshot.keep" => "5", "snapshot.max_gb" => "20", "snapshot.running_only" => "unset"}))
    reply.status.should eq(302)
    defaults = Hotdish::Snapshots::Policy.defaults
    defaults.frequency.should eq("hourly")
    defaults.minute.should eq(15)
    defaults.keep.should eq(5)
    defaults.max_gb.should eq(20)
    defaults.running_only.should be_false
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM audit_log WHERE action = 'settings.update' AND details LIKE '%snapshot.frequency%'", as: Int64).should eq(1)
  end

  it "refuses more than five to keep and an age shorter than the time between snapshots" do
    browser = signed_in_browser
    reply = browser.post("/system/defaults/snapshots", snapshot_form(browser, {"snapshot.keep" => "6"}))
    reply.status.should eq(422)
    reply.body.should contain("Keep the last: pick 1 to 5. A VM can have at most 5 snapshots.")
    reply = browser.post("/system/defaults/snapshots", snapshot_form(browser, {"snapshot.frequency" => "weekly", "snapshot.max_age_days" => "3"}))
    reply.status.should eq(422)
    reply.body.should contain("Delete after (days): 3 days are shorter than the time between snapshots")
    Hotdish::Settings.string("snapshot.frequency").should eq("off")
  end

  it "reads and changes the defaults over the api, one field at a time" do
    browser = signed_in_browser
    reply = browser.get("/api/v1/defaults/snapshots")
    reply.status.should eq(200)
    JSON.parse(reply.body)["defaults"]["frequency"].as_s.should eq("off")
    headers = {"X-CSRF-Token" => browser.csrf}
    reply = browser.post_raw("/api/v1/defaults/snapshots", %({"frequency": "daily", "hour": 4, "keep": 2}), "application/json", headers)
    reply.status.should eq(200)
    json = JSON.parse(reply.body)["defaults"]
    json["frequency"].as_s.should eq("daily")
    json["hour"].as_i.should eq(4)
    json["keep"].as_i.should eq(2)
    json["max_age_days"].as_i.should eq(7)
    reply = browser.post_raw("/api/v1/defaults/snapshots", %({"keep": 9}), "application/json", headers)
    reply.status.should eq(422)
    JSON.parse(reply.body)["error"].as_s.should contain("Keep the last: pick 1 to 5")
    Hotdish::Snapshots::Policy.defaults.keep.should eq(2)
  end

  it "clamps values set by hand outside the form" do
    Hotdish::Settings.set("snapshot.frequency", "sometimes")
    Hotdish::Settings.set("snapshot.keep", "40")
    defaults = Hotdish::Snapshots::Policy.defaults
    defaults.frequency.should eq("off")
    defaults.keep.should eq(5)
  end
end
