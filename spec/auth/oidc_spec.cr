require "../spec_helper"
require "../../src/hotdish/auth/**"
require "./route_support"

module SpecSupport
  class OIDCTransport < Hotdish::Auth::OIDC::Transport
    ISSUER = "https://idp.example.test"
    property token : String = ""
    property discovery_issuer : String = ISSUER
    property authorization_endpoint : String = "#{ISSUER}/authorize"
    property token_endpoint : String = "#{ISSUER}/token"
    property? failure : Bool = false
    getter calls = [] of {String, String, HTTP::Headers, String?}

    def request(method : String, url : String, headers : HTTP::Headers = HTTP::Headers.new, body : String? = nil) : String
      calls << {method, url, headers, body}
      raise Hotdish::Auth::OIDC::Error.new("couldn't reach the identity provider") if failure?
      case url
      when "#{ISSUER}/.well-known/openid-configuration"
        {issuer: discovery_issuer, authorization_endpoint: authorization_endpoint, token_endpoint: token_endpoint, jwks_uri: "#{ISSUER}/keys"}.to_json
      when "#{ISSUER}/keys"
        SpecSupport.fixture("auth/oidc_jwks.json")
      when "#{ISSUER}/token"
        {id_token: token, access_token: "unused-access-token", token_type: "Bearer"}.to_json
      else
        raise Hotdish::Auth::OIDC::Error.new("unexpected test endpoint")
      end
    end
  end

  class_property oidc_transport = OIDCTransport.new

  def self.oidc_configure : Nil
    Hotdish::Auth.create_user("admin", "correct horse battery") unless Hotdish::Auth.find_user("admin")
    {
      "enabled" => "true", "issuer" => OIDCTransport::ISSUER, "client_id" => "hotdish-client",
      "callback_url" => "https://panel.test/login/oidc/callback", "username" => "admin",
      "identity_claim" => "sub", "allowed_logins" => "userid:42",
    }.each { |key, value| Hotdish::Settings.set("auth.oidc.#{key}", value) }
    Hotdish::Settings.set_secret("auth.oidc.client_secret", "spec-client-secret")
  end

  def self.oidc_browser : RouteBrowser
    browser = RouteBrowser.new
    browser.remote = Socket::IPAddress.new("127.0.0.1", 50000)
    browser.extra_headers = {"X-Forwarded-Proto" => "https", "X-Forwarded-For" => "100.100.100.42"}
    browser
  end

  def self.oidc_claims(nonce : String) : Hash(String, JSON::Any)
    JSON.parse({iss: OIDCTransport::ISSUER, aud: "hotdish-client", sub: "userid:42", nonce: nonce, iat: Time.utc.to_unix, exp: (Time.utc + 5.minutes).to_unix}.to_json).as_h
  end

  def self.oidc_token(claims : Hash(String, JSON::Any), algorithm : JWT::Algorithm = JWT::Algorithm::RS256) : String
    type = algorithm == JWT::Algorithm::ES256 ? "ec" : "rsa"
    JWT.encode(claims, fixture("auth/oidc_#{type}_private.pem"), algorithm, kid: "spec-#{type}")
  end

  def self.oidc_begin(browser : RouteBrowser) : HTTP::Params
    csrf = browser.hidden_csrf("/login")
    reply = browser.post("/login/oidc", {"_csrf" => csrf})
    reply.status.should eq(303)
    URI.parse(reply.location.as(String)).query_params
  end

  def self.oidc_complete(browser : RouteBrowser, params : HTTP::Params) : RouteBrowser::Reply
    oidc_transport.token = oidc_token(oidc_claims(params["nonce"]))
    browser.get("/login/oidc/callback?#{HTTP::Params.encode({"state" => params["state"], "code" => "spec-code"})}")
  end
end

Spec.before_each do
  Hotdish::Auth::OIDC.limiter.reset
  SpecSupport.oidc_transport = SpecSupport::OIDCTransport.new
  Hotdish::Auth::OIDC.client = Hotdish::Auth::OIDC::Client.new(SpecSupport.oidc_transport)
end

Spec.after_each do
  Hotdish::Auth::OIDC.client = Hotdish::Auth::OIDC::Client.new
end

describe "OpenID Connect sign-in" do
  it "is disabled by default and leaves password sign-in available" do
    Hotdish::Auth.create_user("admin", "correct horse battery")
    browser = SpecSupport.oidc_browser
    browser.get("/login").body.should_not contain("Sign in with OpenID Connect")
    browser.sign_in("admin", "correct horse battery").location.should eq("/account/totp/setup")
  end

  it "completes the code flow with PKCE, an authenticated token request and an audited session" do
    SpecSupport.oidc_configure
    browser = SpecSupport.oidc_browser
    browser.get("/login").body.should contain("Sign in with OpenID Connect")
    params = SpecSupport.oidc_begin(browser)
    params["response_type"].should eq("code")
    params["response_mode"].should eq("query")
    params["redirect_uri"].should eq("https://panel.test/login/oidc/callback")
    params["scope"].should eq("openid profile email")
    params["code_challenge_method"].should eq("S256")
    params["client_secret"]?.should be_nil
    reply = SpecSupport.oidc_complete(browser, params)
    reply.location.should eq("/")
    reply.cookie("hotdish_oidc").as(HTTP::Cookie).value.should eq("")
    cookie = reply.cookie("hotdish_session").as(HTTP::Cookie)
    cookie.secure.should be_true
    cookie.http_only.should be_true
    token_call = SpecSupport.oidc_transport.calls.find { |call| call[0] == "POST" }.as({String, String, HTTP::Headers, String?})
    token_call[2]["Authorization"].should eq("Basic #{Base64.strict_encode("hotdish-client:spec-client-secret")}")
    body = HTTP::Params.parse(token_call[3].as(String))
    body["code"].should eq("spec-code")
    body["client_secret"]?.should be_nil
    Base64.urlsafe_encode(Digest::SHA256.digest(body["code_verifier"]), padding: false).should eq(params["code_challenge"])
    browser.get("/account").status.should eq(200)
    browser.post("/logout", {} of String => String).status.should eq(403)
    audit = Hotdish.db.reader.query_one("SELECT details FROM audit_log WHERE action = 'auth.login'", as: String)
    audit.should contain("userid:42")
    audit.should_not contain("spec-client-secret")
    browser.post("/logout", {"_csrf" => browser.csrf}).location.should eq("/login")
    browser.get("/account").location.should eq("/login")
  end

  it "requires HTTPS and the login form token before starting" do
    SpecSupport.oidc_configure
    browser = SpecSupport.oidc_browser
    browser.post("/login/oidc", {"_csrf" => "wrong"}).status.should eq(400)
    csrf = browser.hidden_csrf("/login")
    browser.extra_headers.clear
    browser.post("/login/oidc", {"_csrf" => csrf}).status.should eq(403)
    SpecSupport.oidc_transport.calls.should be_empty
  end

  it "limits new authorization requests before contacting the provider" do
    SpecSupport.oidc_configure
    11.times { Hotdish::Auth::OIDC.limiter.take? }
    expect_raises(Hotdish::Auth::OIDC::Error, /too many/) { Hotdish::Auth::OIDC.start }
    SpecSupport.oidc_transport.calls.should be_empty
  end

  it "binds callbacks to the initiating browser and consumes each attempt once" do
    SpecSupport.oidc_configure
    browser = SpecSupport.oidc_browser
    params = SpecSupport.oidc_begin(browser)
    other = SpecSupport.oidc_browser
    SpecSupport.oidc_complete(other, params).status.should eq(403)
    SpecSupport.oidc_complete(browser, params).status.should eq(303)
    SpecSupport.oidc_complete(browser, params).status.should eq(403)
    SpecSupport.oidc_transport.calls.count { |call| call[0] == "POST" }.should eq(1)
  end

  it "rejects expired attempts, changed configuration and provider cancellation" do
    SpecSupport.oidc_configure
    browser = SpecSupport.oidc_browser
    expired = SpecSupport.oidc_begin(browser)
    Hotdish.db.writer.exec("UPDATE oidc_login_attempts SET expires_at = 0")
    SpecSupport.oidc_complete(browser, expired).status.should eq(403)
    changed = SpecSupport.oidc_begin(browser)
    Hotdish::Settings.set("auth.oidc.client_id", "changed-client")
    SpecSupport.oidc_complete(browser, changed).status.should eq(403)
    cancelled = SpecSupport.oidc_begin(browser)
    browser.get("/login/oidc/callback?state=#{cancelled["state"]}&error=access_denied").status.should eq(403)
    SpecSupport.oidc_transport.calls.none? { |call| call[0] == "POST" }.should be_true
  end

  it "handles provider failures without creating a session or exposing credentials" do
    SpecSupport.oidc_configure
    browser = SpecSupport.oidc_browser
    SpecSupport.oidc_transport.failure = true
    reply = browser.post("/login/oidc", {"_csrf" => browser.hidden_csrf("/login")})
    reply.status.should eq(403)
    reply.body.should_not contain("spec-client-secret")
    reply.cookie("hotdish_session").should be_nil
  end

  it "supports form body client authentication" do
    SpecSupport.oidc_configure
    Hotdish::Settings.set("auth.oidc.token_auth_method", "client_secret_post")
    browser = SpecSupport.oidc_browser
    SpecSupport.oidc_complete(browser, SpecSupport.oidc_begin(browser)).status.should eq(303)
    token_call = SpecSupport.oidc_transport.calls.find { |call| call[0] == "POST" }.as({String, String, HTTP::Headers, String?})
    token_call[2]["Authorization"]?.should be_nil
    HTTP::Params.parse(token_call[3].as(String))["client_secret"].should eq("spec-client-secret")
  end

  it "enforces the access policy after authentication and revokes sessions after configuration changes" do
    SpecSupport.oidc_configure
    browser = SpecSupport.oidc_browser
    Hotdish::Settings.set("auth.oidc.allowed_logins", "userid:99")
    SpecSupport.oidc_complete(browser, SpecSupport.oidc_begin(browser)).status.should eq(403)
    Hotdish::Settings.set("auth.oidc.policy", "all")
    Hotdish::Settings.set("auth.oidc.blocked_logins", "userid:42")
    SpecSupport.oidc_complete(browser, SpecSupport.oidc_begin(browser)).status.should eq(403)
    Hotdish::Settings.set("auth.oidc.blocked_logins", "")
    SpecSupport.oidc_complete(browser, SpecSupport.oidc_begin(browser)).status.should eq(303)
    browser.get("/account").status.should eq(200)
    Hotdish::Settings.set("auth.oidc.client_id", "replacement-client")
    browser.get("/account").location.should eq("/login")
  end

  it "saves provider settings without displaying the secret and rejects an invalid callback" do
    browser = signed_in_browser
    form = {
      "_csrf" => browser.csrf, "auth.oidc.enabled" => "true", "auth.oidc.username" => "admin",
      "auth.oidc.issuer" => SpecSupport::OIDCTransport::ISSUER, "auth.oidc.client_id" => "hotdish-client",
      "auth.oidc.client_secret" => "spec-client-secret", "auth.oidc.callback_url" => "https://panel.test/login/oidc/callback",
      "auth.oidc.identity_claim" => "sub", "auth.oidc.token_auth_method" => "client_secret_basic",
      "auth.oidc.policy" => "allowlist", "auth.oidc.allowed_logins" => "userid:42",
    }
    browser.post("/system/integrations/oidc", form.merge({"auth.oidc.callback_url" => "http://panel.test/wrong"})).status.should eq(422)
    Hotdish::Auth::OIDC.available?.should be_false
    browser.post("/system/integrations/oidc", form).status.should eq(302)
    Hotdish::Settings.secret("auth.oidc.client_secret").should eq("spec-client-secret")
    Hotdish.db.reader.query_one("SELECT value FROM settings WHERE key = 'auth.oidc.client_secret'", as: String).should_not eq("spec-client-secret")
    browser.get("/system/integrations/oidc").body.should_not contain("spec-client-secret")
    browser.post("/system/integrations/oidc", form.merge({"auth.oidc.client_secret" => ""})).status.should eq(302)
    Hotdish::Settings.secret("auth.oidc.client_secret").should eq("spec-client-secret")
    browser.post("/system/integrations/oidc", form.merge({"auth.oidc.client_secret" => "", "clear[]" => "auth.oidc.client_secret"})).status.should eq(422)
  end
end

describe Hotdish::Auth::OIDC::Client do
  it "validates RSA and EC signatures" do
    SpecSupport.oidc_configure
    config = Hotdish::Auth::OIDC::Configuration.load
    [JWT::Algorithm::RS256, JWT::Algorithm::ES256].each do |algorithm|
      token = SpecSupport.oidc_token(SpecSupport.oidc_claims("nonce"), algorithm)
      Hotdish::Auth::OIDC.client.verify(config, token, "nonce").login.should eq("userid:42")
    end
  end

  it "rejects missing required claims and incorrect issuer, audience, nonce and times" do
    SpecSupport.oidc_configure
    config = Hotdish::Auth::OIDC::Configuration.load
    variants = %w[iss aud sub nonce exp iat].map do |claim|
      claims = SpecSupport.oidc_claims("nonce")
      claims.delete(claim)
      claims
    end
    {"iss" => JSON::Any.new("https://untrusted.test"), "aud" => JSON::Any.new("other-client"), "nonce" => JSON::Any.new("different"), "exp" => JSON::Any.new(0_i64), "iat" => JSON::Any.new((Time.utc + 1.hour).to_unix), "sub" => JSON::Any.new("")}.each do |claim, value|
      variants << SpecSupport.oidc_claims("nonce").merge({claim => value})
    end
    variants.each do |claims|
      expect_raises(Hotdish::Auth::OIDC::Error) do
        Hotdish::Auth::OIDC.client.verify(config, SpecSupport.oidc_token(claims), "nonce")
      end
    end
    SpecSupport.oidc_transport.calls.none?(&.[1].includes?("untrusted.test")).should be_true
  end

  it "requires the correct authorized party for tokens with multiple audiences" do
    SpecSupport.oidc_configure
    config = Hotdish::Auth::OIDC::Configuration.load
    claims = SpecSupport.oidc_claims("nonce")
    claims["aud"] = JSON.parse(["hotdish-client", "another-client"].to_json)
    expect_raises(Hotdish::Auth::OIDC::Error) { Hotdish::Auth::OIDC.client.verify(config, SpecSupport.oidc_token(claims), "nonce") }
    claims["azp"] = JSON::Any.new("another-client")
    expect_raises(Hotdish::Auth::OIDC::Error) { Hotdish::Auth::OIDC.client.verify(config, SpecSupport.oidc_token(claims), "nonce") }
    claims["azp"] = JSON::Any.new("hotdish-client")
    Hotdish::Auth::OIDC.client.verify(config, SpecSupport.oidc_token(claims), "nonce").login.should eq("userid:42")
  end

  it "requires a verified email when email matching is selected" do
    SpecSupport.oidc_configure
    Hotdish::Settings.set("auth.oidc.identity_claim", "email")
    config = Hotdish::Auth::OIDC::Configuration.load
    claims = SpecSupport.oidc_claims("nonce")
    claims["email"] = JSON::Any.new("alice@example.com")
    expect_raises(Hotdish::Auth::OIDC::Error) { Hotdish::Auth::OIDC.client.verify(config, SpecSupport.oidc_token(claims), "nonce") }
    claims["email_verified"] = JSON::Any.new(true)
    Hotdish::Auth::OIDC.client.verify(config, SpecSupport.oidc_token(claims), "nonce").login.should eq("alice@example.com")
  end

  it "rejects invalid signatures and unsupported signing algorithms" do
    SpecSupport.oidc_configure
    config = Hotdish::Auth::OIDC::Configuration.load
    claims = SpecSupport.oidc_claims("nonce")
    tokens = [JWT.encode(claims, "", JWT::Algorithm::None), JWT.encode(claims, "spec-secret", JWT::Algorithm::HS256)]
    parts = SpecSupport.oidc_token(claims).split('.')
    parts[2] = Base64.urlsafe_encode(Bytes.new(256, 0_u8), padding: false)
    tokens << parts.join('.')
    tokens.each do |token|
      expect_raises(Hotdish::Auth::OIDC::Error) { Hotdish::Auth::OIDC.client.verify(config, token, "nonce") }
    end
  end

  it "rejects mismatched discovery and insecure endpoints" do
    SpecSupport.oidc_configure
    SpecSupport.oidc_transport.discovery_issuer = "https://other.example.test"
    expect_raises(Hotdish::Auth::OIDC::Error) { Hotdish::Auth::OIDC.start }
    SpecSupport.oidc_transport.discovery_issuer = SpecSupport::OIDCTransport::ISSUER
    SpecSupport.oidc_transport.authorization_endpoint = "http://idp.example.test/authorize"
    expect_raises(Hotdish::Auth::OIDC::Error) { Hotdish::Auth::OIDC.start }
    expect_raises(Hotdish::Auth::OIDC::Error) { Hotdish::Auth::OIDC::Transport.new.request("GET", "http://idp.example.test/keys") }
  end
end
