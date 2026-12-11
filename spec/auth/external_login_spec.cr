require "../spec_helper"
require "../../src/hotdish/auth/**"
require "./route_support"

describe Hotdish::Auth::ExternalLogin do
  it "adds external login storage without changing existing password sessions" do
    database = Hotdish::Database.new(File.join(SpecSupport.tmpdir, "upgrade.db"))
    database.migrate!(Hotdish::CONTROLLER_MIGRATIONS.reject { |migration| migration.version == 14 })
    user_id = database.writer.exec("INSERT INTO users (username, password_hash) VALUES ('admin', 'spec-hash')").last_insert_id
    database.writer.exec("INSERT INTO sessions (token_hash, user_id, csrf_token, totp_verified, expires_at) VALUES ('spec-token', ?, 'spec-csrf', 1, 9999999999)", user_id)
    database.migrate!(Hotdish::CONTROLLER_MIGRATIONS)
    session = database.reader.query_one("SELECT token_hash, csrf_token, totp_verified, external_provider FROM sessions", as: {String, String, Int64, String?})
    session.should eq({"spec-token", "spec-csrf", 1_i64, nil})
    database.reader.query_one("SELECT COUNT(*) FROM oidc_login_attempts", as: Int64).should eq(0)
  ensure
    database.try(&.close)
  end

  it "defaults to an empty allowlist for each provider" do
    ["tailscale", "oidc"].each do |provider|
      Hotdish::Settings.set("auth.#{provider}.enabled", "true")
      Hotdish::Auth::ExternalLogin.allowed?(provider, "alice@example.com").should be_false
    end
    Hotdish::Auth::ExternalLogin.allowed?("unknown", "alice@example.com").should be_false
  end

  it "supports exact allowlists, allow all, block all, and blocklist precedence" do
    ["tailscale", "oidc"].each do |provider|
      prefix = "auth.#{provider}"
      Hotdish::Settings.set("#{prefix}.enabled", "true")
      Hotdish::Settings.set("#{prefix}.allowed_logins", "alice@example.com")
      Hotdish::Auth::ExternalLogin.allowed?(provider, "alice@example.com").should be_true
      Hotdish::Auth::ExternalLogin.allowed?(provider, "Alice@example.com").should be_false
      Hotdish::Auth::ExternalLogin.allowed?(provider, "bob@example.com").should be_false
      Hotdish::Settings.set("#{prefix}.policy", "all")
      Hotdish::Auth::ExternalLogin.allowed?(provider, "bob@example.com").should be_true
      Hotdish::Auth::ExternalLogin.allowed?(provider, "").should be_false
      Hotdish::Settings.set("#{prefix}.blocked_logins", "alice@example.com")
      Hotdish::Auth::ExternalLogin.allowed?(provider, "alice@example.com").should be_false
      Hotdish::Settings.set("#{prefix}.policy", "allowlist")
      Hotdish::Auth::ExternalLogin.allowed?(provider, "alice@example.com").should be_false
      Hotdish::Settings.set("#{prefix}.policy", "block")
      Hotdish::Auth::ExternalLogin.allowed?(provider, "bob@example.com").should be_false
      Hotdish::Settings.set("#{prefix}.policy", "unknown")
      Hotdish::Auth::ExternalLogin.allowed?(provider, "alice@example.com").should be_false
      Hotdish::Settings.set("#{prefix}.enabled", "false")
      Hotdish::Settings.set("#{prefix}.policy", "all")
      Hotdish::Auth::ExternalLogin.allowed?(provider, "bob@example.com").should be_false
    end
  end

  it "revokes only disallowed external sessions when access settings are saved" do
    browser = signed_in_browser
    user = Hotdish::Auth.find_user("admin").as(Hotdish::Auth::User)
    Hotdish::Settings.set("auth.tailscale.enabled", "true")
    Hotdish::Settings.set("auth.tailscale.policy", "all")
    Hotdish::Settings.set("auth.tailscale.username", "admin")
    alice, _ = Hotdish::Auth::Sessions.create(user.id, totp_verified: true, external_provider: "tailscale", external_identity: "alice@example.com")
    bob, _ = Hotdish::Auth::Sessions.create(user.id, totp_verified: true, external_provider: "tailscale", external_identity: "bob@example.com")
    form = {"_csrf" => browser.csrf, "auth.tailscale.enabled" => "true", "auth.tailscale.username" => "admin", "auth.tailscale.policy" => "all", "auth.tailscale.blocked_logins" => "alice@example.com"}
    browser.post("/system/integrations/tailscale-auth", form).status.should eq(302)
    Hotdish::Auth::Sessions.find(alice).should be_nil
    Hotdish::Auth::Sessions.find(bob).should_not be_nil
    Hotdish::Auth::Sessions.count_for(user.id).should eq(2)
    browser.post("/system/integrations/tailscale-auth", form.merge({"auth.tailscale.policy" => "block"})).status.should eq(302)
    Hotdish::Auth::Sessions.find(bob).should be_nil
    browser.get("/account").status.should eq(200)
    Hotdish::Auth::Sessions.count_for(user.id).should eq(1)
  end

  it "rechecks the policy when an existing session is used" do
    user_id = Hotdish::Auth.create_user("admin", "correct horse battery")
    Hotdish::Settings.set("auth.tailscale.enabled", "true")
    Hotdish::Settings.set("auth.tailscale.policy", "all")
    Hotdish::Settings.set("auth.tailscale.username", "admin")
    token, _ = Hotdish::Auth::Sessions.create(user_id, totp_verified: true, external_provider: "tailscale", external_identity: "alice@example.com")
    Hotdish::Auth::Sessions.find(token).should_not be_nil
    Hotdish::Settings.set("auth.tailscale.enabled", "false")
    Hotdish::Auth::Sessions.find(token).should be_nil
    Hotdish::Auth::Sessions.count_for(user_id).should eq(0)
  end

  it "allows saving block all without configured provider credentials" do
    browser = signed_in_browser
    reply = browser.post("/system/integrations/oidc", {"_csrf" => browser.csrf, "auth.oidc.enabled" => "true", "auth.oidc.policy" => "block"})
    reply.status.should eq(302)
    Hotdish::Auth::OIDC.available?.should be_false
  end
end
