require "../spec_helper"
require "../../src/hotdish/auth/**"
require "../../src/hotdish/web/auth_handler"

Hotdish::Auth.bcrypt_cost = 4

module HandlerSupport
  class Result
    getter context : HTTP::Server::Context
    getter reached : Bool

    def initialize(@context, @reached)
    end

    def status : Int32
      context.response.status_code
    end

    def location : String?
      context.response.headers["Location"]?
    end

    def body : String
      context.response.close
      io = context.response.@io.as(IO::Memory)
      text = io.to_s
      text.partition("\r\n\r\n")[2]
    end
  end

  def self.context(method : String, path : String, headers : Hash(String, String) = {} of String => String, body : String? = nil) : HTTP::Server::Context
    http_headers = HTTP::Headers.new
    headers.each { |key, value| http_headers[key] = value }
    if body
      http_headers["Content-Type"] = "application/x-www-form-urlencoded"
      http_headers["Content-Length"] = body.bytesize.to_s
    end
    request = HTTP::Request.new(method, path, http_headers, body)
    HTTP::Server::Context.new(request, HTTP::Server::Response.new(IO::Memory.new))
  end

  def self.run(context : HTTP::Server::Context, *handlers : HTTP::Handler) : Result
    reached = false
    handlers.each_cons(2) { |pair| pair[0].next = pair[1] }
    handlers.last.next = ->(_ctx : HTTP::Server::Context) { reached = true; nil }
    handlers.first.call(context)
    Result.new(context, reached)
  end

  def self.auth(context : HTTP::Server::Context) : Result
    run(context, Hotdish::Web::AuthHandler.new)
  end

  def self.auth_and_csrf(context : HTTP::Server::Context) : Result
    run(context, Hotdish::Web::AuthHandler.new, Hotdish::Web::CsrfHandler.new)
  end

  def self.session(verified : Bool = true) : {String, String, Hotdish::Auth::Sessions::Session}
    id = Hotdish::Auth.find_user("admin").try(&.id) || Hotdish::Auth.create_user("admin", "correct horse battery")
    token, session_id = Hotdish::Auth::Sessions.create(id, totp_verified: verified)
    cookie = "hotdish_session=" + Hotdish::Auth::CookieSigner.sign(token)
    session = Hotdish::Auth::Sessions.find(token).as(Hotdish::Auth::Sessions::Session)
    {cookie, token, session}
  end

  def self.enable_totp(user_id : Int64) : Nil
    _, session_id = Hotdish::Auth::Sessions.create(user_id)
    secret = Hotdish::Auth::TwoFactor.begin_setup(user_id, session_id)
    Hotdish::Auth::TwoFactor.confirm_setup(user_id, session_id, Hotdish::Auth::TOTP.code_at(secret), Time.utc)
  end
end

describe Hotdish::Web::AuthHandler do
  it "redirects unauthenticated html requests to the login page" do
    result = HandlerSupport.auth(HandlerSupport.context("GET", "/vms"))
    result.reached.should be_false
    result.status.should eq(302)
    result.location.should eq("/login")
  end

  it "redirects unauthenticated form posts with a 303" do
    result = HandlerSupport.auth(HandlerSupport.context("POST", "/vms/web01/start", body: "x=1"))
    result.status.should eq(303)
    result.location.should eq("/login")
  end

  it "answers 401 json for unauthenticated api calls" do
    result = HandlerSupport.auth(HandlerSupport.context("GET", "/api/v1/vms"))
    result.reached.should be_false
    result.status.should eq(401)
    result.context.response.headers["Content-Type"].should eq("application/json")
    result.context.response.headers["WWW-Authenticate"].should eq("Bearer")
    JSON.parse(result.body)["error"].as_s.should_not be_empty
  end

  it "answers 401 for unauthenticated websocket upgrades" do
    result = HandlerSupport.auth(HandlerSupport.context("GET", "/ws", {"Upgrade" => "websocket", "Connection" => "Upgrade"}))
    result.reached.should be_false
    result.status.should eq(401)
  end

  it "lets the public prefixes through without a session" do
    ["/login", "/login/totp", "/healthz", "/assets/theme.css", "/assets/vendor/uplot/uPlot.min.css", "/agent/ws"].each do |path|
      HandlerSupport.auth(HandlerSupport.context("GET", path)).reached.should be_true
    end
    ["/loginx", "/healthzz", "/assetsx", "/agentx", "/account/login"].each do |path|
      HandlerSupport.auth(HandlerSupport.context("GET", path)).reached.should be_false
    end
  end

  it "sets the current user from a valid session cookie" do
    cookie, _, session = HandlerSupport.session
    result = HandlerSupport.auth(HandlerSupport.context("GET", "/vms", {"Cookie" => cookie}))
    result.reached.should be_true
    user = result.context.current_user.as(Hotdish::Auth::Identity)
    user.username.should eq("admin")
    user.csrf_token.should eq(session.csrf_token)
    user.totp_verified.should be_true
    user.api_token?.should be_false
  end

  it "ignores cookies with a bad signature and clears them" do
    cookie, token, _ = HandlerSupport.session
    forged = "hotdish_session=#{token}.deadbeef"
    result = HandlerSupport.auth(HandlerSupport.context("GET", "/vms", {"Cookie" => forged}))
    result.reached.should be_false
    result.status.should eq(302)
    result.context.response.cookies["hotdish_session"].value.should eq("")
    result.context.response.cookies["hotdish_session"].expires.should eq(Time.unix(0))
    unsigned = HandlerSupport.auth(HandlerSupport.context("GET", "/vms", {"Cookie" => "hotdish_session=#{token}"}))
    unsigned.reached.should be_false
  end

  it "rejects expired sessions" do
    id = Hotdish::Auth.create_user("admin", "correct horse battery")
    token, _ = Hotdish::Auth::Sessions.create(id, totp_verified: true, now: Time.utc - 13.hours)
    cookie = "hotdish_session=" + Hotdish::Auth::CookieSigner.sign(token)
    HandlerSupport.auth(HandlerSupport.context("GET", "/vms", {"Cookie" => cookie})).reached.should be_false
  end

  it "keeps a session without two factor away from everything but the 2fa pages" do
    cookie, _, _ = HandlerSupport.session(verified: false)
    headers = {"Cookie" => cookie}

    setup = HandlerSupport.auth(HandlerSupport.context("GET", "/vms", headers))
    setup.reached.should be_false
    setup.location.should eq("/account/totp/setup")

    ["/account/totp/setup", "/login/totp", "/logout", "/login"].each do |path|
      HandlerSupport.auth(HandlerSupport.context("GET", path, headers)).reached.should be_true
    end

    api = HandlerSupport.auth(HandlerSupport.context("GET", "/api/v1/vms", headers))
    api.status.should eq(401)
    api.reached.should be_false
  end

  it "sends users with two factor enabled to the code page" do
    cookie, _, session = HandlerSupport.session(verified: false)
    HandlerSupport.enable_totp(session.user_id)
    result = HandlerSupport.auth(HandlerSupport.context("GET", "/vms", {"Cookie" => cookie}))
    result.location.should eq("/login/totp")
  end

  it "authenticates bearer tokens and names the token" do
    HandlerSupport.session
    raw, _ = Hotdish::Auth::APITokens.create("laptop", "full")
    result = HandlerSupport.auth(HandlerSupport.context("POST", "/api/v1/vms", {"Authorization" => "Bearer #{raw}"}, body: "x=1"))
    result.reached.should be_true
    user = result.context.current_user.as(Hotdish::Auth::Identity)
    user.api_token?.should be_true
    user.token_name.should eq("laptop")
    user.username.should eq("admin")
    user.session_id.should be_nil
    user.can_write?.should be_true
  end

  it "accepts the bearer scheme case-insensitively" do
    HandlerSupport.session
    raw, _ = Hotdish::Auth::APITokens.create("laptop", "full")
    HandlerSupport.auth(HandlerSupport.context("GET", "/api/v1/vms", {"Authorization" => "bearer #{raw}"})).reached.should be_true
  end

  it "refuses read tokens on anything but GET and HEAD" do
    HandlerSupport.session
    raw, _ = Hotdish::Auth::APITokens.create("reader", "read")
    headers = {"Authorization" => "Bearer #{raw}"}
    HandlerSupport.auth(HandlerSupport.context("GET", "/api/v1/vms", headers)).reached.should be_true
    HandlerSupport.auth(HandlerSupport.context("HEAD", "/api/v1/vms", headers)).reached.should be_true
    ["POST", "PUT", "PATCH", "DELETE"].each do |method|
      result = HandlerSupport.auth(HandlerSupport.context(method, "/api/v1/vms/web01/start", headers))
      result.reached.should be_false
      result.status.should eq(403)
    end
  end

  it "answers 401 for an unknown or revoked token even on html paths" do
    HandlerSupport.session
    bad = HandlerSupport.auth(HandlerSupport.context("GET", "/vms", {"Authorization" => "Bearer hd_nope"}))
    bad.status.should eq(401)
    bad.reached.should be_false
    raw, token = Hotdish::Auth::APITokens.create("laptop", "full")
    Hotdish::Auth::APITokens.revoke(token.id)
    HandlerSupport.auth(HandlerSupport.context("GET", "/api/v1/vms", {"Authorization" => "Bearer #{raw}"})).status.should eq(401)
  end

  it "keeps tokens out of account and token management" do
    HandlerSupport.session
    raw, _ = Hotdish::Auth::APITokens.create("laptop", "full")
    headers = {"Authorization" => "Bearer #{raw}"}
    ["/account", "/account/password", "/system/tokens", "/system/tokens/1/revoke"].each do |path|
      HandlerSupport.auth(HandlerSupport.context("GET", path, headers)).status.should eq(403)
    end
  end

  it "keeps full tokens away from the backup key and recovery kit" do
    HandlerSupport.session
    raw, _ = Hotdish::Auth::APITokens.create("laptop", "full")
    headers = {"Authorization" => "Bearer #{raw}"}
    ["/backups/key", "/backups/key/identity", "/backups/key/kit", "/backups/key/confirm"].each do |path|
      HandlerSupport.auth(HandlerSupport.context("POST", path, headers)).status.should eq(403)
    end
  end

  it "does not let a token reach private paths when no admin exists" do
    raw, _ = Hotdish::Auth::APITokens.create("orphan", "full")
    HandlerSupport.auth(HandlerSupport.context("GET", "/api/v1/vms", {"Authorization" => "Bearer #{raw}"})).status.should eq(401)
  end
end

describe Hotdish::Web::CsrfHandler do
  it "accepts a matching form field" do
    cookie, _, session = HandlerSupport.session
    body = "_csrf=#{URI.encode_www_form(session.csrf_token)}&name=web01"
    result = HandlerSupport.auth_and_csrf(HandlerSupport.context("POST", "/vms/web01/start", {"Cookie" => cookie}, body: body))
    result.reached.should be_true
    result.status.should eq(200)
  end

  it "accepts a matching header" do
    cookie, _, session = HandlerSupport.session
    headers = {"Cookie" => cookie, "X-CSRF-Token" => session.csrf_token}
    HandlerSupport.auth_and_csrf(HandlerSupport.context("POST", "/api/v1/vms", headers, body: "x=1")).reached.should be_true
  end

  it "rejects a missing token with 403" do
    cookie, _, _ = HandlerSupport.session
    result = HandlerSupport.auth_and_csrf(HandlerSupport.context("POST", "/vms/web01/start", {"Cookie" => cookie}, body: "name=web01"))
    result.reached.should be_false
    result.status.should eq(403)
  end

  it "rejects a wrong token with 403" do
    cookie, token, _ = HandlerSupport.session
    ["_csrf=wrong", "_csrf="].each do |body|
      HandlerSupport.auth_and_csrf(HandlerSupport.context("POST", "/x", {"Cookie" => cookie}, body: body)).status.should eq(403)
    end
    HandlerSupport.auth_and_csrf(HandlerSupport.context("POST", "/x", {"Cookie" => cookie, "X-CSRF-Token" => token})).status.should eq(403)
  end

  it "rejects a csrf token from another session" do
    cookie, _, _ = HandlerSupport.session
    _, _, other = HandlerSupport.session
    result = HandlerSupport.auth_and_csrf(HandlerSupport.context("POST", "/x", {"Cookie" => cookie}, body: "_csrf=#{URI.encode_www_form(other.csrf_token)}"))
    result.status.should eq(403)
  end

  it "does not check safe methods" do
    cookie, _, _ = HandlerSupport.session
    ["GET", "HEAD", "OPTIONS"].each do |method|
      HandlerSupport.auth_and_csrf(HandlerSupport.context(method, "/vms", {"Cookie" => cookie})).reached.should be_true
    end
  end

  it "skips bearer requests" do
    HandlerSupport.session
    raw, _ = Hotdish::Auth::APITokens.create("laptop", "full")
    result = HandlerSupport.auth_and_csrf(HandlerSupport.context("POST", "/api/v1/vms", {"Authorization" => "Bearer #{raw}"}, body: "x=1"))
    result.reached.should be_true
  end

  it "leaves the login form to its own token" do
    result = HandlerSupport.auth_and_csrf(HandlerSupport.context("POST", "/login", body: "username=admin"))
    result.reached.should be_true
    cookie, _, _ = HandlerSupport.session
    HandlerSupport.auth_and_csrf(HandlerSupport.context("POST", "/login", {"Cookie" => cookie}, body: "username=admin")).reached.should be_true
  end

  it "guards the pre-2fa pages too" do
    cookie, _, session = HandlerSupport.session(verified: false)
    HandlerSupport.auth_and_csrf(HandlerSupport.context("POST", "/login/totp", {"Cookie" => cookie}, body: "code=123456")).status.should eq(403)
    body = "code=123456&_csrf=#{URI.encode_www_form(session.csrf_token)}"
    HandlerSupport.auth_and_csrf(HandlerSupport.context("POST", "/login/totp", {"Cookie" => cookie}, body: body)).reached.should be_true
  end
end

describe "Hotdish::Web::AuthHandler.same_origin?" do
  it "accepts an origin that matches the host header" do
    context = HandlerSupport.context("GET", "/ws", {"Host" => "panel.example.com", "Origin" => "https://panel.example.com"})
    Hotdish::Web::AuthHandler.same_origin?(context).should be_true
    context = HandlerSupport.context("GET", "/ws", {"Host" => "127.0.0.1:8040", "Origin" => "http://127.0.0.1:8040"})
    Hotdish::Web::AuthHandler.same_origin?(context).should be_true
    context = HandlerSupport.context("GET", "/ws", {"Host" => "Panel.Example.com", "Origin" => "https://panel.example.com:443"})
    Hotdish::Web::AuthHandler.same_origin?(context).should be_true
  end

  it "rejects other hosts, ports and null origins" do
    [
      {"Host" => "panel.example.com", "Origin" => "https://evil.example.net"},
      {"Host" => "panel.example.com", "Origin" => "https://panel.example.com.evil.net"},
      {"Host" => "127.0.0.1:8040", "Origin" => "http://127.0.0.1:9999"},
      {"Host" => "127.0.0.1:8040", "Origin" => "http://127.0.0.1"},
      {"Host" => "panel.example.com", "Origin" => "null"},
      {"Host" => "panel.example.com", "Origin" => "not a url"},
      {"Origin" => "https://panel.example.com"},
    ].each do |headers|
      Hotdish::Web::AuthHandler.same_origin?(HandlerSupport.context("GET", "/ws", headers)).should be_false
    end
  end

  it "needs an origin from browsers but not from token clients" do
    plain = HandlerSupport.context("GET", "/ws", {"Host" => "panel.example.com"})
    Hotdish::Web::AuthHandler.same_origin?(plain).should be_false
    HandlerSupport.session
    raw, _ = Hotdish::Auth::APITokens.create("laptop", "full")
    result = HandlerSupport.auth(HandlerSupport.context("GET", "/ws", {"Host" => "panel.example.com", "Authorization" => "Bearer #{raw}"}))
    Hotdish::Web::AuthHandler.same_origin?(result.context).should be_true
  end
end
