require "./rigs"
require "kemal"
require "../../src/hotdish/web/auth_handler"
require "../../src/hotdish/web/routes/hosts"

Hotdish::Auth.bcrypt_cost = 4
Hotdish::Web::Routes::Hosts.draw

class HostIntakeBrowser
  record Reply, status : Int32, headers : HTTP::Headers, body : String do
    def json : JSON::Any
      JSON.parse(body)
    end
  end

  @@serial = 0

  property cookie : String? = nil
  property bearer : String? = nil
  property csrf : String? = nil

  def self.session : HostIntakeBrowser
    user_id = Hotdish::Auth.find_user("admin").try(&.id) || Hotdish::Auth.create_user("admin", "correct horse battery")
    token, _ = Hotdish::Auth::Sessions.create(user_id, nil, nil, true)
    browser = new
    browser.cookie = Hotdish::Auth::CookieSigner.sign(token)
    browser.csrf = Hotdish::Auth::Sessions.find(token).not_nil!.csrf_token
    browser
  end

  def self.token(scope : String = "full") : HostIntakeBrowser
    Hotdish::Auth.create_user("admin", "correct horse battery") unless Hotdish::Auth.find_user("admin")
    @@serial += 1
    raw, _ = Hotdish::Auth::APITokens.create("intake-#{scope}-#{@@serial}", scope)
    browser = new
    browser.bearer = raw
    browser
  end

  def get(path : String) : Reply
    send("GET", path, nil, {} of String => String)
  end

  def post(path : String, form : Hash(String, String)) : Reply
    fields = form.dup
    csrf.try { |value| fields["_csrf"] = value }
    body = URI::Params.build { |params| fields.each { |key, value| params.add(key, value) } }
    send("POST", path, body, {"Content-Type" => "application/x-www-form-urlencoded"})
  end

  def patch_json(path : String, body : String) : Reply
    send("PATCH", path, body, {"Content-Type" => "application/json"})
  end

  def send(method : String, path : String, body : String?, headers : Hash(String, String)) : Reply
    http_headers = HTTP::Headers.new
    headers.each { |key, value| http_headers[key] = value }
    http_headers["Cookie"] = "hotdish_session=#{cookie}" if cookie
    http_headers["Authorization"] = "Bearer #{bearer}" if bearer
    http_headers["Content-Length"] = body.bytesize.to_s if body
    http_headers["Host"] = "panel.test"
    request = HTTP::Request.new(method, path, http_headers, body)
    io = IO::Memory.new
    response = HTTP::Server::Response.new(io)
    context = HTTP::Server::Context.new(request, response)
    handlers = [Kemal::ExceptionHandler.new, Hotdish::Web::AuthHandler.new, Hotdish::Web::CsrfHandler.new, Kemal::RouteHandler::INSTANCE] of HTTP::Handler
    handlers.each_cons(2) { |pair| pair[0].next = pair[1] }
    handlers.last.next = ->(ctx : HTTP::Server::Context) { ctx.response.status_code = 404; nil }
    handlers.first.call(context)
    response.close
    io.rewind
    parsed = HTTP::Client::Response.from_io(io)
    Reply.new(parsed.status_code, parsed.headers, parsed.body)
  end
end

describe "the take new VMs switch on a host" do
  it "turns it off and on from the host page, shows it, and audits it" do
    browser = HostIntakeBrowser.session
    reply = browser.post("/hosts/1/new-vms", {"on" => "0"})
    reply.status.should eq(302)
    reply.headers["Location"].should start_with("/hosts/1?tab=agent")
    Hotdish::VMs::Intake.accepts?(1_i64).should be_false
    browser.get("/hosts").body.should contain("No new VMs")
    page = browser.get("/hosts/1?tab=agent").body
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
