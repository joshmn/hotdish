require "../auth/route_support"

def s3_form(browser : RouteBrowser, extra : Hash(String, String) = {} of String => String) : Hash(String, String)
  {"_csrf" => browser.csrf, "s3.region" => "us-east-1", "s3.bucket" => "backups", "s3.prefix" => "hotdish", "s3.endpoint" => ""}.merge(extra)
end

def defaults_form(browser : RouteBrowser) : Hash(String, String)
  form = {"_csrf" => browser.csrf}
  Hotdish::Web::Forms::SettingsForm.current_values(Hotdish::Web::Forms::DefaultsForm.fields).each do |key, value|
    field = Hotdish::Web::Forms::DefaultsForm.fields.find { |candidate| candidate.key == key }.as(Hotdish::Web::Forms::SettingsForm::Field)
    next if field.kind == "bool" && value != "true"
    form[key] = value
  end
  form
end

describe "integrations page" do
  it "never renders a secret value and offers replace and clear" do
    browser = signed_in_browser
    Hotdish::Settings.set_secret("s3.secret_key", "TOPSECRETVALUE")
    Hotdish::Settings.set_secret("s3.access_key", "AKIASECRETVALUE")
    Hotdish::Settings.set_secret("smtp.password", "SMTPSECRETVALUE")
    Hotdish::Settings.set_secret("tailscale.oauth_client_secret", "TSSECRETVALUE")
    Hotdish::Settings.set_secret("tailscale.auth_key", "tskey-auth-SECRETVALUE")
    body = ["s3", "smtp", "tailscale"].map { |card| browser.get("/system/integrations/#{card}").body }.join
    ["TOPSECRETVALUE", "AKIASECRETVALUE", "SMTPSECRETVALUE", "TSSECRETVALUE", "SECRETVALUE"].each { |value| body.should_not contain(value) }
    body.scan("data-secret-replace").size.should eq(5)
    body.scan(%(name="clear[]")).size.should eq(5)
    body.should_not match(/type="password"[^>]*value=/)
  end

  it "does not echo a submitted secret back when validation fails" do
    browser = signed_in_browser
    reply = browser.post("/system/integrations/s3", s3_form(browser, {"s3.endpoint" => "not a url", "s3.secret_key" => "TOPSECRETVALUE"}))
    reply.status.should eq(422)
    reply.body.should_not contain("TOPSECRETVALUE")
    Hotdish::Settings.secret_set?("s3.secret_key").should be_false
  end

  it "saves a replacement and audits the field name only" do
    browser = signed_in_browser
    reply = browser.post("/system/integrations/s3", s3_form(browser, {"s3.secret_key" => "TOPSECRETVALUE"}))
    reply.status.should eq(302)
    Hotdish::Settings.secret("s3.secret_key").should eq("TOPSECRETVALUE")
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM audit_log WHERE details LIKE '%TOPSECRET%'", as: Int64).should eq(0)
    browser.get("/system/integrations/s3").body.should_not contain("TOPSECRETVALUE")
  end

  it "clears a secret and audits it" do
    browser = signed_in_browser
    Hotdish::Settings.set_secret("s3.secret_key", "TOPSECRETVALUE")
    Hotdish::Settings.set_secret("s3.access_key", "AKIAEXAMPLE")
    body = URI::Params.build do |params|
      s3_form(browser).each { |key, value| params.add(key, value) }
      params.add("clear[]", "s3.secret_key")
    end
    reply = browser.post_raw("/system/integrations/s3", body, "application/x-www-form-urlencoded")
    reply.status.should eq(302)
    Hotdish::Settings.secret_set?("s3.secret_key").should be_false
    Hotdish::Settings.secret("s3.access_key").should eq("AKIAEXAMPLE")
    details = JSON.parse(Hotdish.db.reader.query_one("SELECT details FROM audit_log WHERE action = 'settings.update' ORDER BY id DESC LIMIT 1", as: String))
    details["cleared"].as_a.map(&.as_s).should eq(["s3.secret_key"])
    details.to_json.should_not contain("TOPSECRETVALUE")
  end

  it "preserves repeated secret clear fields in a multipart submission" do
    browser = signed_in_browser
    Hotdish::Settings.set_secret("s3.access_key", "ACCESSSECRET")
    Hotdish::Settings.set_secret("s3.secret_key", "SIGNINGSECRET")
    fields = s3_form(browser).to_a + [{"clear[]", "s3.access_key"}, {"clear[]", "s3.secret_key"}]
    boundary = "clear-secrets-boundary"
    body = String.build do |io|
      fields.each do |name, value|
        io << "--#{boundary}\r\nContent-Disposition: form-data; name=\"#{name}\"\r\n\r\n#{value}\r\n"
      end
      io << "--#{boundary}--\r\n"
    end
    reply = browser.post_raw("/system/integrations/s3", body, "multipart/form-data; boundary=#{boundary}")
    reply.status.should eq(302)
    Hotdish::Settings.secret_set?("s3.access_key").should be_false
    Hotdish::Settings.secret_set?("s3.secret_key").should be_false
    details = Hotdish.db.reader.query_one("SELECT details FROM audit_log WHERE action = 'settings.update' ORDER BY id DESC LIMIT 1", as: String)
    JSON.parse(details)["cleared"].as_a.map(&.as_s).should eq(["s3.access_key", "s3.secret_key"])
  end

  it "refuses to clear a plain field or a secret from another card" do
    browser = signed_in_browser
    body = URI::Params.build do |params|
      s3_form(browser).each { |key, value| params.add(key, value) }
      params.add("clear[]", "s3.bucket")
      params.add("clear[]", "smtp.password")
    end
    browser.post_raw("/system/integrations/s3", body, "application/x-www-form-urlencoded").status.should eq(422)
  end

  it "runs the test buttons inline and keeps what was typed" do
    browser = signed_in_browser
    reply = browser.post("/system/integrations/s3/test", s3_form(browser, {"s3.bucket" => "typed-bucket"}))
    reply.status.should eq(200)
    reply.body.should contain("put get delete ok")
    reply.body.should contain(%(value="typed-bucket"))
    Hotdish::Settings.stored?("s3.bucket").should be_false
    browser.post("/system/integrations/smtp/test", {"_csrf" => browser.csrf}).body.should contain("250 queued")
    browser.post("/system/integrations/deadman/test", {"_csrf" => browser.csrf}).status.should eq(404)
  end

  it "answers a test with json and uses typed values without saving them" do
    browser = signed_in_browser
    Hotdish::Settings.set("s3.bucket", "saved-bucket")
    seen = nil.as(String?)
    Hotdish::Settings.with_overrides({"s3.bucket" => "typed-bucket"}) { seen = Hotdish::Settings.string("s3.bucket") }
    seen.should eq("typed-bucket")
    Hotdish::Settings.string("s3.bucket").should eq("saved-bucket")
    reply = browser.post_raw("/system/integrations/s3/test", URI::Params.encode(s3_form(browser, {"s3.secret_key" => "TYPEDSECRET"})), "application/x-www-form-urlencoded", {"Accept" => "application/json"})
    reply.status.should eq(200)
    json = JSON.parse(reply.body)
    json["ok"].as_bool.should be_true
    reply.body.should_not contain("TYPEDSECRET")
    Hotdish::Settings.secret_set?("s3.secret_key").should be_false
    Hotdish::Settings.string("s3.bucket").should eq("saved-bucket")
  end

  it "rejects a typed value that wouldn't save, without running the test" do
    browser = signed_in_browser
    reply = browser.post_raw("/system/integrations/s3/test", URI::Params.encode(s3_form(browser, {"s3.endpoint" => "not a url"})), "application/x-www-form-urlencoded", {"Accept" => "application/json"})
    JSON.parse(reply.body)["ok"].as_bool.should be_false
  end

  it "lists the integrations with their state and links to each page" do
    browser = signed_in_browser
    body = browser.get("/system/integrations").body
    ["s3", "smtp", "tailscale", "deadman"].each { |card| body.should contain(%(href="/system/integrations/#{card}")) }
    body.should contain("Not set up")
    browser.get("/system/integrations/nope").status.should eq(404)
  end

  it "redacts every stored secret from messages" do
    Hotdish::Settings.set_secret("s3.secret_key", "TOPSECRETVALUE")
    Hotdish::Settings.set_secret("smtp.password", "SMTPSECRETVALUE")
    Hotdish::Web::Forms::SettingsForm.redact("auth failed for TOPSECRETVALUE and SMTPSECRETVALUE").should eq("auth failed for [redacted] and [redacted]")
    Hotdish::Web::Forms::SettingsForm.redact("nothing here").should eq("nothing here")
  end
end

describe "defaults page" do
  it "shows the effective vm username and does not store it when untouched" do
    browser = signed_in_browser
    Hotdish.db.writer.exec("UPDATE images SET default_username = 'debian' WHERE name = 'ubuntu-24.04'")
    browser.get("/system/defaults/vm").body.should contain(%(name="vm.username" type="text" autocomplete="off" spellcheck="false" value="debian"))
    reply = browser.post("/system/defaults", defaults_form(browser))
    reply.status.should eq(302)
    Hotdish::Settings.stored?("vm.username").should be_false
  end

  it "stores the username once it is changed" do
    browser = signed_in_browser
    form = defaults_form(browser).merge({"vm.username" => "deploy"})
    browser.post("/system/defaults", form).status.should eq(302)
    Hotdish::Settings.stored?("vm.username").should be_true
    Hotdish::Settings.string("vm.username").should eq("deploy")
  end
end
