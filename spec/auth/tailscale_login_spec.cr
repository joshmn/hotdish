require "../spec_helper"
require "../../src/hotdish/auth/**"
require "./route_support"

def tailscale_browser : RouteBrowser
  browser = RouteBrowser.new
  browser.remote = Socket::IPAddress.new("127.0.0.1", 50000)
  browser.extra_headers = {
    "X-Forwarded-Proto"    => "https",
    "X-Forwarded-For"      => "100.100.100.10",
    "Tailscale-User-Login" => "alice@example.com",
  }
  browser
end

def enable_tailscale_login : Int64
  user_id = Hotdish::Auth.create_user("admin", "correct horse battery")
  Hotdish::Settings.set("auth.tailscale.enabled", "true")
  Hotdish::Settings.set("auth.tailscale.username", "admin")
  Hotdish::Settings.set("auth.tailscale.allowed_logins", "alice@example.com, bob@example.com")
  user_id
end

def sign_in_with_tailscale(browser : RouteBrowser) : RouteBrowser::Reply
  browser.post("/login/tailscale", {"_csrf" => browser.hidden_csrf("/login")})
end

describe "Tailscale sign-in" do
  it "is disabled by default" do
    user_id = Hotdish::Auth.create_user("admin", "correct horse battery")
    browser = tailscale_browser
    browser.get("/login").body.should_not contain("Sign in with Tailscale")
    sign_in_with_tailscale(browser).status.should eq(403)
    Hotdish::Auth::Sessions.count_for(user_id).should eq(0)
  end

  it "creates a verified, secure session for an explicitly allowed identity and audits the login" do
    user_id = enable_tailscale_login
    browser = tailscale_browser
    browser.get("/login").body.should contain("Sign in with Tailscale")
    reply = sign_in_with_tailscale(browser)
    reply.status.should eq(303)
    reply.location.should eq("/")
    reply.headers["Cache-Control"].should eq("no-store")
    cookie = reply.cookie("hotdish_session").as(HTTP::Cookie)
    cookie.secure.should be_true
    cookie.http_only.should be_true
    cookie.samesite.should eq(HTTP::Cookie::SameSite::Lax)
    token = Hotdish::Auth::CookieSigner.verify(cookie.value).as(String)
    session = Hotdish::Auth::Sessions.find(token).as(Hotdish::Auth::Sessions::Session)
    session.user_id.should eq(user_id)
    session.totp_verified.should be_true
    session.remember.should be_false
    session.source_ip.should eq("100.100.100.10")
    browser.get("/account").status.should eq(200)
    row = Hotdish.db.reader.query_one("SELECT actor, source_ip, details FROM audit_log WHERE action = 'auth.login'", as: {String, String, String})
    row[0].should eq("admin")
    row[1].should eq("100.100.100.10")
    details = JSON.parse(row[2])
    details["method"].as_s.should eq("tailscale")
    details["tailscale_login"].as_s.should eq("alice@example.com")
  end

  it "requires an exact allowlist match and an existing local account" do
    user_id = enable_tailscale_login
    ["other@example.com", "Alice@example.com", "alice@example.com,bob@example.com", "", "=?utf-8?q?alice?="].each do |login|
      browser = tailscale_browser
      browser.extra_headers["Tailscale-User-Login"] = login
      browser.get("/login").body.should_not contain("Sign in with Tailscale")
      sign_in_with_tailscale(browser).status.should eq(403)
    end
    Hotdish::Settings.set("auth.tailscale.username", "missing")
    sign_in_with_tailscale(tailscale_browser).status.should eq(403)
    Hotdish::Auth::Sessions.count_for(user_id).should eq(0)
  end

  it "does not accept identity headers from remote peers or configured forwarding proxies" do
    user_id = enable_tailscale_login
    Hotdish::Settings.set("panel.trusted_proxies", "192.0.2.10")
    ["100.100.100.10", "192.0.2.10"].each do |address|
      browser = tailscale_browser
      browser.remote = Socket::IPAddress.new(address, 50000)
      sign_in_with_tailscale(browser).status.should eq(403)
    end
    browser = tailscale_browser
    browser.remote = nil
    sign_in_with_tailscale(browser).status.should eq(403)
    Hotdish::Auth::Sessions.count_for(user_id).should eq(0)
  end

  it "requires HTTPS and a user identity, and refuses Funnel requests" do
    user_id = enable_tailscale_login
    ["X-Forwarded-Proto", "Tailscale-User-Login"].each do |header|
      browser = tailscale_browser
      browser.extra_headers.delete(header)
      sign_in_with_tailscale(browser).status.should eq(403)
    end
    browser = tailscale_browser
    browser.extra_headers["Tailscale-Funnel-Request"] = "?1"
    sign_in_with_tailscale(browser).status.should eq(403)
    Hotdish::Auth::Sessions.count_for(user_id).should eq(0)
  end

  it "accepts the local IPv6 Serve proxy" do
    enable_tailscale_login
    browser = tailscale_browser
    browser.remote = Socket::IPAddress.new("::1", 50000)
    sign_in_with_tailscale(browser).status.should eq(303)
  end

  it "requires the login form token before creating a session" do
    user_id = enable_tailscale_login
    browser = tailscale_browser
    browser.post("/login/tailscale", {"_csrf" => "wrong"}).status.should eq(400)
    browser.get("/login")
    browser.post("/login/tailscale", {"_csrf" => "wrong"}).status.should eq(400)
    browser.post("/login/tailscale", {} of String => String).status.should eq(400)
    Hotdish::Auth::Sessions.count_for(user_id).should eq(0)
  end

  it "replaces an existing pending session" do
    user_id = enable_tailscale_login
    browser = tailscale_browser
    browser.sign_in("admin", "correct horse battery")
    old_token = Hotdish::Auth::CookieSigner.verify(browser.jar["hotdish_session"]).as(String)
    browser.post("/login/tailscale", {"_csrf" => browser.jar["hotdish_login"]}).status.should eq(303)
    Hotdish::Auth::Sessions.find(old_token).should be_nil
    Hotdish::Auth::Sessions.count_for(user_id).should eq(1)
  end

  it "protects mutations with CSRF and stays signed out after logout" do
    user_id = enable_tailscale_login
    browser = tailscale_browser
    sign_in_with_tailscale(browser)
    browser.post("/logout", {} of String => String).status.should eq(403)
    browser.post("/logout", {"_csrf" => browser.csrf}).location.should eq("/login")
    browser.get("/account").location.should eq("/login")
    browser.get("/login").body.should contain("Sign in with Tailscale")
    Hotdish::Auth::Sessions.count_for(user_id).should eq(0)
  end

  it "rechecks the allowlist and enable setting when the form is submitted" do
    enable_tailscale_login
    browser = tailscale_browser
    csrf = browser.hidden_csrf("/login")
    Hotdish::Settings.set("auth.tailscale.allowed_logins", "bob@example.com")
    browser.post("/login/tailscale", {"_csrf" => csrf}).status.should eq(403)
    Hotdish::Settings.set("auth.tailscale.allowed_logins", "alice@example.com")
    Hotdish::Settings.set("auth.tailscale.enabled", "false")
    browser.post("/login/tailscale", {"_csrf" => csrf}).status.should eq(403)
  end

  it "lets an administrator configure sign-in and rejects invalid settings" do
    browser = signed_in_browser
    page = browser.get("/system/integrations/tailscale-auth")
    page.status.should eq(200)
    page.body.should contain("Allowed Tailscale logins")
    form = {
      "_csrf"                         => browser.csrf,
      "auth.tailscale.enabled"        => "true",
      "auth.tailscale.username"       => "admin",
      "auth.tailscale.allowed_logins" => "alice@example.com, bob@example.com",
    }
    browser.post("/system/integrations/tailscale-auth", form.merge({"auth.tailscale.allowed_logins" => "*"})).status.should eq(422)
    browser.post("/system/integrations/tailscale-auth", form.merge({"auth.tailscale.username" => "missing"})).status.should eq(422)
    Hotdish::Auth::TailscaleLogin.enabled?.should be_false
    browser.post("/system/integrations/tailscale-auth", form).status.should eq(302)
    Hotdish::Auth::TailscaleLogin.enabled?.should be_true
    browser.post("/system/integrations/tailscale-auth", form.merge({"auth.tailscale.enabled" => "false"})).status.should eq(302)
    Hotdish::Auth::TailscaleLogin.enabled?.should be_false
  end
end
