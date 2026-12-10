require "./support/http"

private def with_socket_server(& : String -> Nil) : Nil
  server = HTTP::Server.new(Hotdish::Web::App.handler)
  address = server.bind_tcp("127.0.0.1", 0)
  spawn { server.listen }
  yield "http://127.0.0.1:#{address.port}"
ensure
  server.try(&.close)
end

private def websocket_headers(browser : WebBrowser? = nil) : HTTP::Headers
  headers = HTTP::Headers{
    "Connection"            => "Upgrade",
    "Upgrade"               => "websocket",
    "Sec-WebSocket-Version" => "13",
    "Sec-WebSocket-Key"     => Base64.strict_encode("sixteen-byte-key!"),
  }
  browser.try(&.bearer).try { |token| headers["Authorization"] = "Bearer #{token}" }
  browser.try(&.cookie).try { |cookie| headers["Cookie"] = "hotdish_session=#{cookie}" }
  headers
end

private def websocket_close(url : String, headers : HTTP::Headers) : {Int32, String}
  closed = Channel({Int32, String}).new(1)
  socket = HTTP::WebSocket.new(url.sub("http://", "ws://"), headers)
  socket.on_close { |code, reason| closed.send({code.to_i, reason}) }
  spawn { socket.run }
  select
  when result = closed.receive
    result
  when timeout(3.seconds)
    fail "the websocket did not close"
  end
ensure
  socket.try(&.close)
end

describe "native Amber websocket transport" do
  before_each { WebHttp.setup }

  it "preserves the event socket JSON protocol for read-only token clients" do
    browser = WebBrowser.token("read")
    with_socket_server do |base|
      socket = HTTP::WebSocket.new("#{base.sub("http://", "ws://")}/ws", websocket_headers(browser))
      messages = Channel(String).new(1)
      socket.on_message { |message| messages.send(message) }
      spawn { socket.run }
      socket.send({op: "ping"}.to_json)
      select
      when message = messages.receive
        reply = JSON.parse(message)
        reply["topic"].as_s.should eq("")
        reply["type"].as_s.should eq("pong")
      when timeout(3.seconds)
        fail "the event socket did not answer the protocol ping"
      end
    ensure
      socket.try(&.close)
    end
  end

  it "authenticates parameterized socket paths before switching protocols" do
    with_socket_server do |base|
      reply = HTTP::Client.get("#{base}/ws/terminal/web01", websocket_headers)
      reply.status_code.should eq(401)
      reply.headers.has_key?("Sec-WebSocket-Accept").should be_false
    end
  end

  it "passes the decoded VM path parameter through the native route to the terminal session" do
    browser = WebBrowser.token
    with_socket_server do |base|
      code, reason = websocket_close("#{base}/ws/terminal/missing%2Dvm", websocket_headers(browser))
      code.should eq(Hotdish::Realtime::CloseCode::ERROR)
      reason.should contain("no VM named missing-vm")
    end
  end

  it "uses the same native path dispatch for VNC" do
    browser = WebBrowser.token
    with_socket_server do |base|
      code, reason = websocket_close("#{base}/ws/vnc/missing-vnc", websocket_headers(browser))
      code.should eq(Hotdish::Realtime::CloseCode::ERROR)
      reason.should contain("no VM named missing-vnc")
    end
  end

  it "keeps read-only tokens out of interactive VM sockets" do
    browser = WebBrowser.token("read")
    with_socket_server do |base|
      code, reason = websocket_close("#{base}/ws/terminal/missing-vm", websocket_headers(browser))
      code.should eq(Hotdish::Realtime::CloseCode::POLICY)
      reason.should contain("read only")
    end
  end

  it "passes the host path parameter to the session-only terminal adapter" do
    browser = WebBrowser.session
    with_socket_server do |base|
      headers = websocket_headers(browser)
      headers["Origin"] = base
      code, reason = websocket_close("#{base}/ws/hosts/987654/terminal", headers)
      code.should eq(Hotdish::Realtime::CloseCode::POLICY)
      reason.should contain("that host doesn't exist")
    end
  end

  it "refuses cross-origin handshakes before upgrading" do
    browser = WebBrowser.session
    with_socket_server do |base|
      headers = websocket_headers(browser)
      headers["Origin"] = "https://unrelated.example"
      HTTP::Client.get("#{base}/ws/hosts/1/terminal", headers).status_code.should eq(403)
    end
  end

  it "returns not found for ordinary HTTP requests to socket paths" do
    browser = WebBrowser.token
    with_socket_server do |base|
      headers = HTTP::Headers{"Authorization" => "Bearer #{browser.bearer}"}
      HTTP::Client.get("#{base}/ws/terminal/web01", headers).status_code.should eq(404)
    end
  end
end
