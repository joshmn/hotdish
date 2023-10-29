require "../spec_helper"
require "../../src/hotdish/cli/client"

private def with_server(handler : Proc(HTTP::Server::Context, Nil), &)
  server = HTTP::Server.new { |context| handler.call(context) }
  address = server.bind_tcp("127.0.0.1", 0)
  spawn { server.listen }
  Fiber.yield
  begin
    yield "http://127.0.0.1:#{address.port}"
  ensure
    server.close
  end
end

describe Hotdish::CLI::Client do
  it "sends the bearer token and decodes json" do
    seen = nil.as(String?)
    handler = ->(context : HTTP::Server::Context) do
      seen = context.request.headers["Authorization"]?
      context.response.content_type = "application/json"
      context.response.print(%({"vms":[{"name":"web01"}]}))
    end
    with_server(handler) do |url|
      response = Hotdish::CLI::Client.new(url, "abc").get("/api/v1/vms")
      response["vms"][0]["name"].as_s.should eq("web01")
    end
    seen.should eq("Bearer abc")
  end

  it "posts json bodies" do
    body = nil.as(String?)
    handler = ->(context : HTTP::Server::Context) do
      body = context.request.body.try(&.gets_to_end)
      context.response.status_code = 202
      context.response.print(%({"job_id":7}))
    end
    with_server(handler) do |url|
      response = Hotdish::CLI::Client.new(url, "abc").post("/api/v1/vms", {"name" => "web01"})
      response["job_id"].as_i.should eq(7)
    end
    JSON.parse(body.as(String))["name"].as_s.should eq("web01")
  end

  it "passes query parameters" do
    seen = nil.as(String?)
    handler = ->(context : HTTP::Server::Context) do
      seen = context.request.query
      context.response.print("{}")
    end
    with_server(handler) do |url|
      Hotdish::CLI::Client.new(url, "abc").get("/api/v1/audit", {"since" => "24h"})
    end
    seen.should eq("since=24h")
  end

  it "maps the api error message and status" do
    handler = ->(context : HTTP::Server::Context) do
      context.response.status_code = 409
      context.response.print(%({"error":"web01 is protected"}))
    end
    with_server(handler) do |url|
      error = expect_raises(Hotdish::CLI::ApiError, "web01 is protected") do
        Hotdish::CLI::Client.new(url, "abc").post("/api/v1/vms/web01/stop")
      end
      error.status.should eq(409)
    end
  end

  it "explains a rejected token" do
    handler = ->(context : HTTP::Server::Context) do
      context.response.status_code = 401
      context.response.print("unauthorized")
    end
    with_server(handler) do |url|
      expect_raises(Hotdish::CLI::ApiError, /hotdish login/) { Hotdish::CLI::Client.new(url, "bad").get("/api/v1/vms") }
    end
  end

  it "complains when the panel answers with html" do
    handler = ->(context : HTTP::Server::Context) do
      context.response.content_type = "text/html"
      context.response.print("<html>login</html>")
    end
    with_server(handler) do |url|
      expect_raises(Hotdish::CLI::ApiError, /isn't json/) { Hotdish::CLI::Client.new(url, "x").get("/api/v1/vms") }
    end
  end

  it "reports redirects" do
    handler = ->(context : HTTP::Server::Context) do
      context.response.status_code = 302
      context.response.headers["Location"] = "/login"
    end
    with_server(handler) do |url|
      expect_raises(Hotdish::CLI::ApiError, /redirected to \/login/) { Hotdish::CLI::Client.new(url, "x").get("/api/v1/vms") }
    end
  end

  it "reports an unreachable panel" do
    server = TCPServer.new("127.0.0.1", 0)
    port = server.local_address.port
    server.close
    expect_raises(Hotdish::CLI::ConnectionError, /couldn't reach/) do
      Hotdish::CLI::Client.new("http://127.0.0.1:#{port}", "x").get("/api/v1/vms")
    end
  end

  it "builds websocket urls" do
    client = Hotdish::CLI::Client.new("https://panel.example:8040/sub", "x")
    client.websocket_uri("/ws").to_s.should eq("wss://panel.example:8040/sub/ws")
    uri = Hotdish::CLI::Client.new("http://10.0.0.1:8040", "x").websocket_uri("/ws/terminal/web01", {"mode" => "ssh", "cols" => "80"})
    uri.to_s.should eq("ws://10.0.0.1:8040/ws/terminal/web01?mode=ssh&cols=80")
  end

  it "requires a scheme in the panel url" do
    expect_raises(Hotdish::CLI::UsageError) { Hotdish::CLI::Client.parse_url("panel.example") }
    expect_raises(Hotdish::CLI::UsageError) { Hotdish::CLI::Client.parse_url("ftp://panel.example") }
  end

  it "falls back to plain text and status messages" do
    Hotdish::CLI::Client.error_message(500, "boom\nmore").should eq("boom")
    Hotdish::CLI::Client.error_message(502, "<html></html>").should eq("the panel answered with http status 502")
    Hotdish::CLI::Client.error_message(422, %({"errors":["a","b"]})).should eq("a, b")
  end
end
