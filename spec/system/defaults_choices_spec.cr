require "../auth/route_support"

def full_defaults(browser : RouteBrowser, extra : Hash(String, String) = {} of String => String) : Hash(String, String)
  form = {"_csrf" => browser.csrf}
  fields = Hotdish::Web::Forms::DefaultsForm.fields
  Hotdish::Web::Forms::SettingsForm.current_values(fields).each do |key, value|
    field = fields.find { |candidate| candidate.key == key }.as(Hotdish::Web::Forms::SettingsForm::Field)
    next if field.kind == "bool" && value != "true"
    form[key] = value
  end
  extra.each { |key, value| value == "unset" ? form.delete(key) : (form[key] = value) }
  form
end

describe "defaults page hardening and server settings" do
  it "shows the new sections with today's defaults and saving untouched changes nothing" do
    browser = signed_in_browser
    page = browser.get("/system/defaults").body
    page.should contain("How hosts reach this panel")
    page.should contain("Host hardening")
    page.should contain("Opening the panel to the internet")
    servers = browser.get("/system/defaults/servers").body
    servers.should contain("safe to open to the internet")
    servers.should contain(%(href="/system/defaults/hardening"))
    browser.get("/system/defaults/nope").status.should eq(404)
    browser.post("/system/defaults", full_defaults(browser)).status.should eq(302)
    Hotdish::HostHardening::Policy.panel_choices.factory?.should be_true
    Hotdish::Settings.string("agent.connect").should eq("tailscale")
    Hotdish::Settings.bool("panel.public").should be_false
  end

  it "saves cleaned up lists and turned off items" do
    browser = signed_in_browser
    form = full_defaults(browser, {"hardening.ssh_listen" => "allowlist", "hardening.ssh_allow" => "203.0.113.4, 10.0.0.0/8", "hardening.firewall" => "extra", "hardening.firewall_allow" => "443\n51820/udp", "hardening.updates" => "unset"})
    browser.post("/system/defaults", form).status.should eq(302)
    choices = Hotdish::HostHardening::Policy.panel_choices
    choices.ssh_allow.should eq(["203.0.113.4", "10.0.0.0/8"])
    choices.firewall_allow.should eq(["443/tcp", "51820/udp"])
    choices.updates.should be_false
    Hotdish::Settings.string("hardening.ssh_allow").should eq("203.0.113.4\n10.0.0.0/8")
  end

  it "refuses choices that would lock people out and keeps what was there" do
    browser = signed_in_browser
    reply = browser.post("/system/defaults", full_defaults(browser, {"hardening.ssh_listen" => "allowlist", "hardening.ssh_allow" => ""}))
    reply.status.should eq(422)
    reply.body.should contain("Host hardening: Add at least one address")
    reply = browser.post("/system/defaults", full_defaults(browser, {"hardening.ssh_listen" => "allowlist", "hardening.ssh_allow" => "203.0.113.4", "hardening.firewall" => "off"}))
    reply.status.should eq(422)
    reply.body.should contain("needs the firewall")
    browser.post("/system/defaults", full_defaults(browser, {"hardening.ssh_allow" => "not-an-ip!"})).status.should eq(422)
    Hotdish::Settings.string("hardening.ssh_listen").should eq("tailscale")
  end

  it "needs a public address before servers can use one, and keeps it as a full agent url" do
    browser = signed_in_browser
    reply = browser.post("/system/defaults", full_defaults(browser, {"agent.connect" => "public"}))
    reply.status.should eq(422)
    reply.body.should contain("enter the address your hosts should use")
    browser.post("/system/defaults", full_defaults(browser, {"agent.connect" => "public", "agent.public_url" => "203.0.113.10"})).status.should eq(302)
    Hotdish::Settings.string("agent.public_url").should eq("https://203.0.113.10:8041")
    Hotdish::Settings.list("agent.tls_names").should contain("203.0.113.10")
    Hotdish::Remote.public?.should be_true
  end

  it "saves one section without touching the others" do
    browser = signed_in_browser
    Hotdish::Settings.set("hardening.updates", "false")
    reply = browser.post("/system/defaults/retention", {"_csrf" => browser.csrf, "audit.retention_days" => "120", "terminal.recording_retention_days" => "30", "terminal.idle_minutes" => "60"})
    reply.status.should eq(302)
    reply.location.should eq("/system/defaults/retention")
    Hotdish::Settings.string("audit.retention_days").should eq("120")
    Hotdish::Settings.bool("hardening.updates").should be_false
    form = full_defaults(browser, {"hardening.ssh_listen" => "allowlist", "hardening.ssh_allow" => ""}).select { |key, _| key == "_csrf" || key.starts_with?("hardening.") }
    bad = browser.post("/system/defaults/hardening", form)
    bad.status.should eq(422)
    bad.body.should contain("Add at least one address")
  end
end

describe "defaults page server check-ins" do
  it "shows the check-ins section with its tab and today's timing" do
    browser = signed_in_browser
    browser.get("/system/defaults").body.should contain("Host check-ins")
    page = browser.get("/system/defaults/checkins").body
    page.should contain(">Check-ins<")
    page.should contain(%(name="agent.heartbeat_seconds"))
    page.should contain(%(value="15"))
    page.should contain(%(name="agent.sample_seconds"))
    page.should contain("spots a dead host sooner")
    page.should contain("at least 3 times this long")
  end

  it "saves new timing and tells connected servers right away" do
    browser = signed_in_browser
    calls = 0
    Hotdish::Remote.checkins_changed = -> { calls += 1; nil }
    begin
      reply = browser.post("/system/defaults/checkins", {"_csrf" => browser.csrf, "agent.heartbeat_seconds" => "5", "agent.sample_seconds" => "10"})
      reply.status.should eq(302)
      Hotdish::Checkins.heartbeat_seconds.should eq(5)
      Hotdish::Checkins.sample_seconds.should eq(10)
      calls.should eq(1)
      browser.post("/system/defaults/checkins", {"_csrf" => browser.csrf, "agent.heartbeat_seconds" => "5", "agent.sample_seconds" => "10"}).status.should eq(302)
      calls.should eq(1)
    ensure
      Hotdish::Remote.checkins_changed = -> { }
    end
  end

  it "keeps the old, longer limit for a while after lowering the check-in time" do
    browser = signed_in_browser
    browser.post("/system/defaults/checkins", {"_csrf" => browser.csrf, "agent.heartbeat_seconds" => "40", "agent.sample_seconds" => "2"}).status.should eq(302)
    browser.post("/system/defaults/checkins", {"_csrf" => browser.csrf, "agent.heartbeat_seconds" => "2", "agent.sample_seconds" => "2"}).status.should eq(302)
    Hotdish::Checkins.dead_after.should eq(120)
  end

  it "refuses times out of range" do
    browser = signed_in_browser
    reply = browser.post("/system/defaults/checkins", {"_csrf" => browser.csrf, "agent.heartbeat_seconds" => "1", "agent.sample_seconds" => "61"})
    reply.status.should eq(422)
    reply.body.should contain("must be at least 2")
    reply.body.should contain("must be at most 60")
    Hotdish::Settings.stored?("agent.heartbeat_seconds").should be_false
  end

  it "refuses a check-in time the host offline rule can't cover 3 times over" do
    browser = signed_in_browser
    reply = browser.post("/system/defaults/checkins", {"_csrf" => browser.csrf, "agent.heartbeat_seconds" => "41", "agent.sample_seconds" => "2"})
    reply.status.should eq(422)
    reply.body.should contain("the Host stopped checking in rule waits 120 seconds, and it has to be at least 3 times the check-in time. Pick 40 seconds or less")
    Hotdish::Checkins.heartbeat_seconds.should eq(15)
    browser.post("/system/defaults/checkins", {"_csrf" => browser.csrf, "agent.heartbeat_seconds" => "40", "agent.sample_seconds" => "2"}).status.should eq(302)
    Hotdish.db.writer.exec("UPDATE alert_rules SET threshold = 360 WHERE key = 'host_offline'")
    browser.post("/system/defaults/checkins", {"_csrf" => browser.csrf, "agent.heartbeat_seconds" => "120", "agent.sample_seconds" => "2"}).status.should eq(302)
    Hotdish::Checkins.heartbeat_seconds.should eq(120)
  end
end
