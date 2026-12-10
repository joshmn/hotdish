require "./support/http"

private def raw_head(address : Socket::IPAddress, path : String, cookie : String?) : {HTTP::Client::Response, String}
  socket = TCPSocket.new(address.address, address.port)
  socket.read_timeout = 5.seconds
  socket << "HEAD #{path} HTTP/1.1\r\nHost: panel.test\r\nConnection: close\r\n"
  socket << "Cookie: hotdish_session=#{cookie}\r\n" if cookie
  socket << "\r\n"
  socket.flush
  response = HTTP::Client::Response.from_io(socket, ignore_body: true)
  {response, socket.gets_to_end}
ensure
  socket.try(&.close)
end

describe Hotdish::Web::HeadHandler do
  it "discards streamed CSV, rendered pages and error bodies while preserving their lengths" do
    WebHttp.setup
    browser = WebBrowser.session
    Hotdish::Audit.record("vm.start", Hotdish::Audit::Actor.new("admin"), target: "web01")
    server = HTTP::Server.new(Hotdish::Web::App.handler)
    address = server.bind_tcp("127.0.0.1", 0)
    spawn { server.listen }
    Fiber.yield
    ["/audit.csv", "/account", "/missing-page"].each do |path|
      expected = browser.get(path)
      response, trailing = raw_head(address, path, browser.cookie)
      response.status_code.should eq(expected.status)
      response.headers["Content-Type"].should eq(expected.headers["Content-Type"])
      response.headers["Content-Length"].to_i.should eq(expected.body.bytesize)
      trailing.should be_empty
    end
    denied = WebBrowser.new.get("/api/v1/jobs")
    response, trailing = raw_head(address, "/api/v1/jobs", nil)
    response.status_code.should eq(401)
    response.headers["Content-Length"].to_i.should eq(denied.body.bytesize)
    trailing.should be_empty
  ensure
    server.try(&.close)
  end

  it "keeps an explicit content length for a file without streaming it" do
    io = IO::Memory.new
    response = HTTP::Server::Response.new(io)
    context = HTTP::Server::Context.new(HTTP::Request.new("HEAD", "/file"), response)
    handler = Hotdish::Web::HeadHandler.new
    handler.next = ->(request_context : HTTP::Server::Context) do
      request_context.response.content_length = 512
      nil
    end
    handler.call(context)
    response.close
    io.rewind
    parsed = HTTP::Client::Response.from_io(io, ignore_body: true)
    parsed.headers["Content-Length"].should eq("512")
    io.gets_to_end.should be_empty
  end
end
