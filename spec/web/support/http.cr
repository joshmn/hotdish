require "./all"
require "../../vms/support/stub_host"
require "../../../src/hotdish/web/auth_handler"

Hotdish::Auth.bcrypt_cost = 4

Hotdish::Web::Routes::Dashboard.draw
Hotdish::Web::Routes::VMs.draw
Hotdish::Web::Routes::Jobs.draw
Hotdish::Web::Routes::Scripts.draw
Hotdish::Web::Routes::Network.draw
Hotdish::Web::Routes::Drift.draw
Hotdish::Web::Routes::Firewalls.draw

class WebBrowser
  record Reply, status : Int32, headers : HTTP::Headers, body : String do
    def location : String?
      headers["Location"]?
    end

    def json : JSON::Any
      JSON.parse(body)
    end
  end

  @@serial = 0

  property cookie : String? = nil
  property bearer : String? = nil
  property csrf : String? = nil
  property remote : String? = nil

  def self.session : WebBrowser
    user_id = Hotdish::Auth.find_user("admin").try(&.id) || Hotdish::Auth.create_user("admin", "correct horse battery")
    token, id = Hotdish::Auth::Sessions.create(user_id, nil, nil, true)
    browser = new
    browser.cookie = Hotdish::Auth::CookieSigner.sign(token)
    browser.csrf = Hotdish::Auth::Sessions.find(token).not_nil!.csrf_token
    browser
  end

  def self.token(scope : String = "full") : WebBrowser
    Hotdish::Auth.create_user("admin", "correct horse battery") unless Hotdish::Auth.find_user("admin")
    @@serial += 1
    raw, _ = Hotdish::Auth::APITokens.create("cli-#{scope}-#{@@serial}", scope)
    browser = new
    browser.bearer = raw
    browser
  end

  def get(path : String) : Reply
    send("GET", path, nil, {} of String => String)
  end

  def post(path : String, form : Hash(String, String) = {} of String => String, with_csrf : Bool = true) : Reply
    fields = form.dup
    fields["_csrf"] = csrf.not_nil! if with_csrf && csrf
    body = URI::Params.build { |params| fields.each { |key, value| params.add(key, value) } }
    send("POST", path, body, {"Content-Type" => "application/x-www-form-urlencoded"})
  end

  def post_json(path : String, body : String, with_csrf : Bool = true) : Reply
    headers = {"Content-Type" => "application/json"}
    headers["X-CSRF-Token"] = csrf.not_nil! if with_csrf && csrf
    send("POST", path, body, headers)
  end

  def send(method : String, path : String, body : String?, headers : Hash(String, String)) : Reply
    http_headers = HTTP::Headers.new
    headers.each { |key, value| http_headers[key] = value }
    http_headers["Cookie"] = "hotdish_session=#{cookie}" if cookie
    http_headers["Authorization"] = "Bearer #{bearer}" if bearer
    http_headers["Content-Length"] = body.bytesize.to_s if body
    http_headers["Host"] = "panel.test"
    request = HTTP::Request.new(method, path, http_headers, body)
    remote.try { |address| request.remote_address = Socket::IPAddress.new(address, 40000) }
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

module WebHttp
  def self.setup : VMSpec::StubHost
    host = VMSpec.setup
    VMSpec.seed_pool
    host
  end

  def self.vm(name : String = "web01", status : String = "ready", locked : Bool = false) : Hotdish::VMs::VM
    Hotdish.db.writer.exec("INSERT INTO vms (host_id, name, mac, image_id, vcpus, ram_mb, disk_gb, status, protected) VALUES (1, ?, ?, 1, 2, 4096, 40, ?, ?)", name, "52:54:00:#{Random::Secure.hex(3).scan(/../).map(&.[0]).join(":")}", status, locked ? 1 : 0)
    Hotdish::VMs::Repo.find_by_name!(name)
  end

  def self.table_counts : Hash(String, Int64)
    tables = Hotdish.db.reader.query_all("SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' AND name NOT LIKE 'schema%'", as: String)
    tables.to_h { |table| {table, Hotdish.db.reader.query_one("SELECT COUNT(*) FROM #{table}", as: Int64)} }
  end
end
