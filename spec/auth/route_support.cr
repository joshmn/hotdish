require "../spec_helper"
require "kemal"
require "../../src/hotdish/auth/**"
require "../../src/hotdish/tailscale/**"
require "../../src/hotdish/web/auth_handler"
require "../../src/hotdish/web/routes/auth"
require "../../src/hotdish/web/routes/account"
require "../../src/hotdish/web/routes/integrations"
require "../../src/hotdish/web/routes/defaults"
require "../../src/hotdish/web/routes/tokens"
require "../../src/hotdish/web/routes/audit"

module Hotdish
  module S3
    def self.test : String
      "put get delete ok"
    end
  end

  module Mailer
    class Error < Exception
    end

    def self.deliver(subject : String, body : String, recipients : Array(String)? = nil) : String
      "250 queued"
    end
  end
end

Hotdish::Auth.bcrypt_cost = 4
Hotdish::Auth::RecoveryCodes.cost = 4

Hotdish::Web::Routes::Auth.draw
Hotdish::Web::Routes::Account.draw
Hotdish::Web::Routes::Integrations.draw
Hotdish::Web::Routes::Defaults.draw
Hotdish::Web::Routes::Tokens.draw
Hotdish::Web::Routes::Audit.draw

Spec.before_each do
  Hotdish::Auth.bcrypt_limiter.reset
  Hotdish::Auth::CookieSigner.reset_cache
end

class RouteBrowser
  record Reply, status : Int32, headers : HTTP::Headers, body : String, set_cookies : Array(HTTP::Cookie) do
    def location : String?
      headers["Location"]?
    end

    def cookie(name : String) : HTTP::Cookie?
      set_cookies.find { |cookie| cookie.name == name }
    end
  end

  getter jar = {} of String => String
  property extra_headers = {} of String => String
  property remote : Socket::IPAddress? = nil

  def get(path : String, headers : Hash(String, String) = {} of String => String) : Reply
    send("GET", path, nil, headers)
  end

  def post(path : String, form : Hash(String, String), headers : Hash(String, String) = {} of String => String) : Reply
    body = URI::Params.build { |params| form.each { |key, value| params.add(key, value) } }
    send("POST", path, body, headers.merge({"Content-Type" => "application/x-www-form-urlencoded"}))
  end

  def post_raw(path : String, body : String, content_type : String, headers : Hash(String, String) = {} of String => String) : Reply
    send("POST", path, body, headers.merge({"Content-Type" => content_type}))
  end

  def send(method : String, path : String, body : String?, headers : Hash(String, String)) : Reply
    http_headers = HTTP::Headers.new
    extra_headers.merge(headers).each { |key, value| http_headers[key] = value }
    http_headers["Cookie"] = jar.map { |name, value| "#{name}=#{value}" }.join("; ") unless jar.empty?
    http_headers["Content-Length"] = body.bytesize.to_s if body
    http_headers["Host"] = "panel.test"
    request = HTTP::Request.new(method, path, http_headers, body)
    remote.try { |address| request.remote_address = address }
    io = IO::Memory.new
    response = HTTP::Server::Response.new(io)
    context = HTTP::Server::Context.new(request, response)
    handlers = [Hotdish::Web::AuthHandler.new, Hotdish::Web::CsrfHandler.new, Kemal::RouteHandler::INSTANCE] of HTTP::Handler
    handlers.each_cons(2) { |pair| pair[0].next = pair[1] }
    handlers.last.next = ->(ctx : HTTP::Server::Context) { ctx.response.status_code = 404; nil }
    begin
      handlers.first.call(context)
    rescue Kemal::Exceptions::RouteNotFound
      response.status_code = 404
    end
    response.close
    io.rewind
    parsed = HTTP::Client::Response.from_io(io)
    cookies = parsed.cookies.to_a
    cookies.each { |cookie| cookie.value.empty? || (cookie.expires && cookie.expires.as(Time) < Time.utc) ? jar.delete(cookie.name) : (jar[cookie.name] = cookie.value) }
    Reply.new(parsed.status_code, parsed.headers, parsed.body, cookies)
  end

  def csrf : String
    html = get("/account").body
    html.match(/name="csrf-token" content="([^"]+)"/).try(&.[1]) || raise "no csrf token on page"
  end

  def sign_in(username : String, password : String, remember : Bool = false) : Reply
    page = get("/login")
    token = page.body.match(/name="_csrf" value="([^"]+)"/).try(&.[1]) || raise "no login token"
    form = {"_csrf" => token, "username" => username, "password" => password}
    form["remember"] = "1" if remember
    post("/login", form)
  end

  def hidden_csrf(path : String) : String
    get(path).body.match(/name="_csrf" value="([^"]+)"/).try(&.[1]) || raise "no csrf field on #{path}"
  end

  def enroll_totp : {String, Array(String)}
    page = get("/account/totp/setup")
    secret = page.body.match(/user-select-all text-break">([A-Z2-7]+)</).try(&.[1]) || raise "no secret on setup page"
    token = page.body.match(/name="_csrf" value="([^"]+)"/).try(&.[1]) || raise "no csrf on setup page"
    reply = post("/account/totp/setup", {"_csrf" => token, "code" => Hotdish::Auth::TOTP.code_at(secret)})
    codes = reply.body.scan(/user-select-all">([0-9a-f]{5}-[0-9a-f]{5})</).map(&.[1])
    {secret, codes}
  end
end

def signed_in_browser(totp : Bool = true) : RouteBrowser
  Hotdish::Auth.create_user("admin", "correct horse battery") unless Hotdish::Auth.find_user("admin")
  browser = RouteBrowser.new
  browser.sign_in("admin", "correct horse battery")
  browser.enroll_totp if totp
  browser
end
