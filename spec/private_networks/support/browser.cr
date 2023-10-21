require "kemal"
require "../../../src/hotdish/web/auth_handler"
require "../../../src/hotdish/web/routes/private_networks"

Hotdish::Auth.bcrypt_cost = 4
Hotdish::Web::Routes::PrivateNetworks.draw

class PrivateNetworkBrowser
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

  def self.session : PrivateNetworkBrowser
    user_id = Hotdish::Auth.find_user("admin").try(&.id) || Hotdish::Auth.create_user("admin", "correct horse battery")
    token, _ = Hotdish::Auth::Sessions.create(user_id, nil, nil, true)
    browser = new
    browser.cookie = Hotdish::Auth::CookieSigner.sign(token)
    browser.csrf = Hotdish::Auth::Sessions.find(token).not_nil!.csrf_token
    browser
  end

  def self.token(scope : String = "full") : PrivateNetworkBrowser
    Hotdish::Auth.create_user("admin", "correct horse battery") unless Hotdish::Auth.find_user("admin")
    @@serial += 1
    raw, _ = Hotdish::Auth::APITokens.create("pn-#{scope}-#{@@serial}", scope)
    browser = new
    browser.bearer = raw
    browser
  end

  def get(path : String) : Reply
    send("GET", path, nil, {} of String => String)
  end

  def post(path : String, form : Array({String, String}) = [] of {String, String}, with_csrf : Bool = true) : Reply
    fields = form.dup
    fields << {"_csrf", csrf.not_nil!} if with_csrf && csrf
    body = URI::Params.build { |params| fields.each { |(key, value)| params.add(key, value) } }
    send("POST", path, body, {"Content-Type" => "application/x-www-form-urlencoded"})
  end

  def post_json(path : String, body : String) : Reply
    send("POST", path, body, {"Content-Type" => "application/json"})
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
