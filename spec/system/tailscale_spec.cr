require "../spec_helper"
require "http/server"
require "../../src/hotdish/tailscale/**"

class FakeTailscaleAPI
  record Seen, method : String, path : String, query : String?, headers : HTTP::Headers, body : String

  getter requests = [] of Seen
  property token_lifetime : Int32 = 3600
  property device_statuses : Array(Int32) = [] of Int32
  property delete_status : Int32 = 200
  property key_status : Int32 = 200
  getter tokens_issued = 0

  @server : HTTP::Server

  def initialize
    @server = HTTP::Server.new do |context|
      handle(context)
    end
    @address = @server.bind_tcp("127.0.0.1", 0)
    spawn { @server.listen }
    Fiber.yield
  end

  def base_url : String
    "http://127.0.0.1:#{@address.port}"
  end

  def close : Nil
    @server.close
  end

  def seen(method : String, path : String) : Array(Seen)
    requests.select { |entry| entry.method == method && entry.path == path }
  end

  private def handle(context : HTTP::Server::Context) : Nil
    request = context.request
    body = request.body.try(&.gets_to_end) || ""
    @requests << Seen.new(request.method, request.path, request.query, request.headers.dup, body)
    context.response.content_type = "application/json"
    case {request.method, request.path}
    when {"POST", "/api/v2/oauth/token"}
      @tokens_issued += 1
      context.response.print({access_token: "tskey-api-token-#{@tokens_issued}", token_type: "Bearer", expires_in: @token_lifetime, scope: "auth_keys devices:core"}.to_json)
    when {"GET", "/api/v2/tailnet/example.com/devices"}, {"GET", "/api/v2/tailnet/-/devices"}
      if status = @device_statuses.shift?
        context.response.status_code = status
        context.response.print({message: "denied"}.to_json)
      else
        context.response.print(%({"devices":[{"id":"1111","nodeId":"nABC","hostname":"web01","name":"web01.tail.ts.net","addresses":["100.64.0.5","fd7a::5"],"lastSeen":"2026-11-30T10:00:00Z","connectedToControl":true,"tags":["tag:hotdish"]},{"id":"2222","hostname":"Db01","addresses":["100.64.0.6"],"connectedToControl":false},{"id":"3333","hostname":"web01","addresses":["100.64.0.7"],"lastSeen":"2026-11-30T12:00:00Z","connectedToControl":false,"tags":["tag:other"]},{"id":"4444","hostname":"web01","addresses":["100.64.0.8"],"lastSeen":"2026-11-29T12:00:00Z","connectedToControl":false,"tags":["tag:hotdish"]},{"id":"5555","hostname":"stale","addresses":[],"lastSeen":"2020-01-01T00:00:00Z","connectedToControl":false,"tags":["tag:hotdish"]},{"id":"6666","hostname":"nostatus","addresses":[],"tags":["tag:hotdish"]}]}))
      end
    when {"POST", "/api/v2/tailnet/example.com/keys"}, {"POST", "/api/v2/tailnet/-/keys"}
      context.response.status_code = @key_status
      context.response.print(@key_status == 200 ? %({"id":"k123","key":"tskey-auth-secret-abc","created":"2026-12-01T00:00:00Z"}) : %({"message":"tags are not permitted"}))
    when {"DELETE", "/api/v2/device/1111"}, {"DELETE", "/api/v2/device/gone"}
      context.response.status_code = request.path.ends_with?("gone") ? 404 : @delete_status
      context.response.print("{}")
    else
      context.response.status_code = 404
      context.response.print({message: "not found"}.to_json)
    end
  end
end

def tailscale_client(api : FakeTailscaleAPI, tailnet : String = "example.com") : Hotdish::Tailscale::Client
  Hotdish::Tailscale::Client.new("client-id", "client-secret", tailnet, api.base_url, 2.seconds, 2.seconds)
end

describe Hotdish::Tailscale::Client do
  it "gets a token with the client credentials grant" do
    api = FakeTailscaleAPI.new
    begin
      client = tailscale_client(api)
      client.access_token.should eq("tskey-api-token-1")
      request = api.seen("POST", "/api/v2/oauth/token").first
      request.headers["Content-Type"].should eq("application/x-www-form-urlencoded")
      form = URI::Params.parse(request.body)
      form["grant_type"].should eq("client_credentials")
      form["client_id"].should eq("client-id")
      form["client_secret"].should eq("client-secret")
      request.headers["Authorization"]?.should be_nil
    ensure
      api.close
    end
  end

  it "caches the token until it nears expiry" do
    api = FakeTailscaleAPI.new
    begin
      client = tailscale_client(api)
      3.times { client.devices }
      api.tokens_issued.should eq(1)
      api.seen("GET", "/api/v2/tailnet/example.com/devices").each { |entry| entry.headers["Authorization"].should eq("Bearer tskey-api-token-1") }
    ensure
      api.close
    end
  end

  it "fetches a new token when the cached one is about to expire" do
    api = FakeTailscaleAPI.new
    api.token_lifetime = 30
    begin
      client = tailscale_client(api)
      client.devices
      client.devices
      api.tokens_issued.should eq(2)
    ensure
      api.close
    end
  end

  it "retries once with a fresh token after a 401" do
    api = FakeTailscaleAPI.new
    api.device_statuses = [401]
    begin
      client = tailscale_client(api)
      client.devices.size.should eq(6)
      api.tokens_issued.should eq(2)
      api.seen("GET", "/api/v2/tailnet/example.com/devices").last.headers["Authorization"].should eq("Bearer tskey-api-token-2")
    ensure
      api.close
    end
  end

  it "lists devices" do
    api = FakeTailscaleAPI.new
    begin
      devices = tailscale_client(api).devices
      devices.map(&.hostname).should eq(["web01", "Db01", "web01", "web01", "stale", "nostatus"])
      api.seen("GET", "/api/v2/tailnet/example.com/devices").first.query.should eq("fields=all")
      devices[0].tags.should eq(["tag:hotdish"])
      devices[1].tags.should be_empty
      devices[0].id.should eq("1111")
      devices[0].addresses.should eq(["100.64.0.5", "fd7a::5"])
      devices[0].online.should be_true
      devices[0].last_seen.should eq("2026-11-30T10:00:00Z")
      devices[1].online.should be_false
      devices[1].last_seen.should be_nil
      devices[4].online.should be_false
      devices[5].online.should be_false
    ensure
      api.close
    end
  end

  it "only matches devices carrying one of the configured tags" do
    api = FakeTailscaleAPI.new
    begin
      client = tailscale_client(api)
      client.find_by_hostname("db01").should be_nil
      client.find_by_hostname("nope").should be_nil
      client.find_by_hostname("WEB01").try(&.id).should eq("1111")
      Hotdish::Settings.set("tailscale.tags", "tag:other")
      client.find_by_hostname("web01").try(&.id).should eq("3333")
      Hotdish::Settings.set("tailscale.tags", "tag:hotdish")
    ensure
      api.close
    end
  end

  it "mints a single use preauthorized key with tags" do
    api = FakeTailscaleAPI.new
    begin
      key = tailscale_client(api).mint_auth_key(["tag:hotdish", "tag:vm"], "hotdish web01")
      key.should eq("tskey-auth-secret-abc")
      request = api.seen("POST", "/api/v2/tailnet/example.com/keys").first
      request.headers["Authorization"].should eq("Bearer tskey-api-token-1")
      request.headers["Content-Type"].should eq("application/json")
      body = JSON.parse(request.body)
      create = body["capabilities"]["devices"]["create"]
      create["reusable"].as_bool.should be_false
      create["ephemeral"].as_bool.should be_false
      create["preauthorized"].as_bool.should be_true
      create["tags"].as_a.map(&.as_s).should eq(["tag:hotdish", "tag:vm"])
      body["expirySeconds"].as_i.should eq(86400)
      body["description"].as_s.should eq("hotdish web01")
    ensure
      api.close
    end
  end

  it "scrubs the key description" do
    api = FakeTailscaleAPI.new
    begin
      tailscale_client(api).mint_auth_key(["tag:hotdish"], "hotdish \"web_01\"\n<b>x</b>")
      JSON.parse(api.seen("POST", "/api/v2/tailnet/example.com/keys").first.body)["description"].as_s.should eq("hotdish web01bxb")
    ensure
      api.close
    end
  end

  it "uses the default tailnet marker in the path" do
    api = FakeTailscaleAPI.new
    begin
      tailscale_client(api, "-").mint_auth_key(["tag:hotdish"], "x")
      api.seen("POST", "/api/v2/tailnet/-/keys").size.should eq(1)
    ensure
      api.close
    end
  end

  it "refuses to mint without tags" do
    api = FakeTailscaleAPI.new
    begin
      expect_raises(Hotdish::Tailscale::Error, /tag/) { tailscale_client(api).mint_auth_key([] of String, "x") }
      api.requests.should be_empty
    ensure
      api.close
    end
  end

  it "raises with the api message when minting fails" do
    api = FakeTailscaleAPI.new
    api.key_status = 400
    begin
      error = expect_raises(Hotdish::Tailscale::Error, /tags are not permitted/) { tailscale_client(api).mint_auth_key(["tag:x"], "x") }
      error.message.to_s.should_not contain("client-secret")
      error.message.to_s.should_not contain("tskey-api-token")
    ensure
      api.close
    end
  end

  it "deletes a device and treats a missing one as done" do
    api = FakeTailscaleAPI.new
    begin
      client = tailscale_client(api)
      client.delete_device("1111")
      client.delete_device("gone")
      api.seen("DELETE", "/api/v2/device/1111").size.should eq(1)
      api.seen("DELETE", "/api/v2/device/1111").first.headers["Authorization"].should eq("Bearer tskey-api-token-1")
    ensure
      api.close
    end
  end

  it "raises when a delete is refused" do
    api = FakeTailscaleAPI.new
    api.delete_status = 403
    begin
      expect_raises(Hotdish::Tailscale::Error, /403/) { tailscale_client(api).delete_device("1111") }
    ensure
      api.close
    end
  end

  it "explains when the oauth client is rejected" do
    server = HTTP::Server.new do |context|
      context.response.status_code = 401
      context.response.print(%({"error":"invalid_client","error_description":"client authentication failed"}))
    end
    address = server.bind_tcp("127.0.0.1", 0)
    spawn { server.listen }
    Fiber.yield
    begin
      client = Hotdish::Tailscale::Client.new("id", "secret", "-", "http://127.0.0.1:#{address.port}", 2.seconds, 2.seconds)
      error = expect_raises(Hotdish::Tailscale::Error, /client authentication failed/) { client.devices }
      error.message.to_s.should_not contain("secret")
    ensure
      server.close
    end
  end

  it "reports an unreachable server as a tailscale error" do
    server = TCPServer.new("127.0.0.1", 0)
    port = server.local_address.port
    server.close
    client = Hotdish::Tailscale::Client.new("id", "secret", "-", "http://127.0.0.1:#{port}", 1.second, 1.second)
    expect_raises(Hotdish::Tailscale::Error, /couldn't reach Tailscale/) { client.devices }
  end
end

describe Hotdish::Tailscale do
  it "has no client until the oauth client is set" do
    Hotdish::Tailscale.client?.should be_nil
    Hotdish::Settings.set("tailscale.oauth_client_id", "abc")
    Hotdish::Tailscale.client?.should be_nil
    Hotdish::Settings.set_secret("tailscale.oauth_client_secret", "shh")
    first = Hotdish::Tailscale.client?
    first.should_not be_nil
    Hotdish::Tailscale.client?.should be(first)
    Hotdish::Settings.set_secret("tailscale.oauth_client_secret", "changed")
    Hotdish::Tailscale.client?.should_not be(first)
  end

  it "falls back to the static auth key and then to nil" do
    Hotdish::Tailscale.auth_key_for("web01").should be_nil
    Hotdish::Settings.set_secret("tailscale.auth_key", "tskey-auth-static")
    Hotdish::Tailscale.auth_key_for("web01").should eq("tskey-auth-static")
  end

  it "describes what is configured for the test button" do
    Hotdish::Tailscale.check.should eq({false, "Tailscale isn't configured."})
    Hotdish::Settings.set_secret("tailscale.auth_key", "tskey-auth-static")
    ok, message = Hotdish::Tailscale.check
    ok.should be_true
    message.should contain("static auth key")
    Hotdish::Tailscale.test.should eq(message)
  end
end
