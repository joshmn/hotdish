require "./rigs"
require "amber"
require "../../src/hotdish/web/helpers"
require "../../src/hotdish/web/controllers/hosts_controller"
require "../../src/hotdish/web/controllers/host_terminal_controller"

private def read_until(backend : Hotdish::Realtime::Backend, needle : String, timeout : Time::Span = 10.seconds) : String
  seen = IO::Memory.new
  done = Channel(Nil).new(1)
  spawn do
    buffer = Bytes.new(4096)
    loop do
      count = backend.read(buffer)
      break if count <= 0
      seen.write(buffer[0, count])
      break if seen.to_s.includes?(needle)
    end
    done.send(nil)
  end
  select
  when done.receive
  when timeout(timeout)
  end
  seen.to_s
end

private def shell_context(method : String = "GET", body : String? = nil, token : Bool = false, session : Int64? = 5_i64) : HTTP::Server::Context
  headers = HTTP::Headers{"Host" => "panel.test"}
  headers["Content-Type"] = "application/x-www-form-urlencoded" if body
  request = HTTP::Request.new(method, "/hosts/2/terminal", headers, body)
  response = HTTP::Server::Response.new(IO::Memory.new)
  context = HTTP::Server::Context.new(request, response)
  context.current_user = Hotdish::Auth::Identity.new(1_i64, "josh", token ? nil : session, "csrf-token", true, token ? "cli" : nil)
  context
end

private def with_id(context : HTTP::Server::Context, id : Int64) : HTTP::Server::Context
  context.request.matched_route.params["id"] = id.to_s
  context
end

describe "host terminal over the agent" do
  it "opens a root shell on the agent in a pty with the right size, and passes resizes through" do
    rig = MtlsRig.new
    begin
      agent = rig.start_agent
      SpecSupport.eventually(10.seconds) { Hotdish.db.reader.query_one("SELECT status FROM hosts WHERE id = ?", rig.host_id, as: String) == "online" }
      spawned = [] of {Int32, Int32}
      rig.client.pump.root_shell = ->(cols : Int32, rows : Int32) do
        spawned << {cols, rows}
        Hotdish::Realtime::Pty.spawn(["/bin/sh", "-c", "echo \"start term=$TERM size=$(stty size)\"; read line; echo \"got=$line size=$(stty size)\""], {"TERM" => Hotdish::Realtime::RootShell::TERM}, cols, rows)
      end
      remote = Hotdish::Hosts.get(rig.host_id).as(Hotdish::Remote::RemoteHost)
      Hotdish::Realtime::HostShell.supported?(remote).should be_true
      backend = remote.open_root_shell(100, 30)
      read_until(backend, "size=30 100").should contain("start term=xterm-256color size=30 100")
      spawned.should eq([{100, 30}])
      backend.resize(140, 45)
      sleep 200.milliseconds
      backend.write("hello\n".to_slice)
      read_until(backend, "size=45 140").should contain("got=hello size=45 140")
      backend.close
      agent.host.calls.should_not contain("open_serial")
    ensure
      rig.finish
    end
  end

  it "tells the user to update an agent that doesn't know about host shells" do
    rig = LoopRig.new
    rig.start
    rig.settle
    rig.agent.client.dispatcher.open_stream = ->(stream : Hotdish::Remote::Protocol::Params::StreamOpen) do
      raise Hotdish::Host::Error.new("unknown stream kind #{stream[:kind]}")
    end
    expect_raises(Hotdish::Host::Error, "update rack first, its agent is too old to open a shell on the host") do
      rig.remote.open_root_shell(80, 24)
    end
    Hotdish::Remote::StreamBroker.pending_count.should eq(0)
  end

  it "passes other agent errors through as they are" do
    rig = LoopRig.new
    rig.start
    rig.settle
    rig.agent.client.dispatcher.open_stream = ->(_stream : Hotdish::Remote::Protocol::Params::StreamOpen) do
      raise Hotdish::Host::Error.new("could not execute sudo")
    end
    expect_raises(Hotdish::Host::Error, "could not execute sudo") do
      rig.remote.open_root_shell(80, 24)
    end
  end

  it "keeps the stream_open params readable by old and new agents" do
    full = Hotdish::Remote::Protocol::Params::StreamOpen.new(kind: "host_shell", vm: "", token: "abc", cols: 120, rows: 40).to_json
    old = NamedTuple(kind: String, vm: String, token: String).from_json(full)
    old[:kind].should eq("host_shell")
    from_old_panel = Hotdish::Remote::Protocol::Params::StreamOpen.from_json(%({"kind":"serial","vm":"web01","token":"abc"}))
    from_old_panel[:cols].should be_nil
    from_old_panel[:vm].should eq("web01")
  end
end

describe Hotdish::Web::Controllers::HostTerminalController do
  before_each do
    Hotdish::Realtime::HostShell::Tickets.reset!
  end

  it "shows a typed confirm form for a connected remote host" do
    rig = LoopRig.new
    rig.start
    rig.settle
    Hotdish::Realtime::Recordings.begin_session("rack", "josh", "host", true, rig.host_id)
    html = Hotdish::Web::Controllers::HostTerminalController.new(with_id(shell_context, rig.host_id)).confirm_page
    html.should contain(%(data-confirm-name="rack"))
    html.should contain(%(action="/hosts/#{rig.host_id}/terminal"))
    html.should contain("csrf-token")
    html.should contain("root shell")
    html.should contain("Recent sessions")
    html.should contain("/recordings/")
  end

  it "won't open without the exact host name" do
    rig = LoopRig.new
    rig.start
    rig.settle
    context = with_id(shell_context("POST", "confirm_name=rac"), rig.host_id)
    html = Hotdish::Web::Controllers::HostTerminalController.new(context).open_page
    context.response.status_code.should eq(422)
    html.should contain("Type rack to open the terminal")
    html.should_not contain("data-socket-path")
    Hotdish::Realtime::HostShell::Tickets.size.should eq(0)
  end

  it "hands the page a one time socket ticket once the name matches" do
    rig = LoopRig.new
    rig.start
    rig.settle
    context = with_id(shell_context("POST", "confirm_name=rack"), rig.host_id)
    html = Hotdish::Web::Controllers::HostTerminalController.new(context).open_page
    context.response.status_code.should eq(200)
    html.should contain(%(data-socket-path="/ws/hosts/#{rig.host_id}/terminal?ticket=))
    Hotdish::Realtime::HostShell::Tickets.size.should eq(1)
    ticket = html.match(/ticket=([A-Za-z0-9_%-]+)/).not_nil![1]
    Hotdish::Realtime::HostShell::Tickets.claim(URI.decode_www_form(ticket), 5_i64, rig.host_id).should be_true
  end

  it "refuses api tokens on the page and on the open" do
    rig = LoopRig.new
    rig.start
    rig.settle
    get = with_id(shell_context(token: true), rig.host_id)
    Hotdish::Web::Controllers::HostTerminalController.new(get).confirm_page
    get.response.status_code.should eq(403)
    post = with_id(shell_context("POST", "confirm_name=rack", token: true), rig.host_id)
    Hotdish::Web::Controllers::HostTerminalController.new(post).open_page.should_not contain("data-socket-path")
    post.response.status_code.should eq(403)
    Hotdish::Realtime::HostShell::Tickets.size.should eq(0)
  end

  it "says so when the host is offline" do
    id = SpecSupport.add_remote_host("shelf")
    Hotdish::Hosts.register(Hotdish::Remote::RemoteHost.new(id, "shelf"))
    context = with_id(shell_context("POST", "confirm_name=shelf"), id)
    html = Hotdish::Web::Controllers::HostTerminalController.new(context).open_page
    context.response.status_code.should eq(409)
    html.should contain("isn't connected right now")
    Hotdish::Realtime::HostShell::Tickets.size.should eq(0)
  end

  it "still offers a remote host that hasn't connected since the panel started, and says it's offline" do
    id = SpecSupport.add_remote_host("attic")
    get = with_id(shell_context, id)
    html = Hotdish::Web::Controllers::HostTerminalController.new(get).confirm_page
    get.response.status_code.should eq(200)
    html.should contain("attic isn't connected right now")
    post = with_id(shell_context("POST", "confirm_name=attic"), id)
    Hotdish::Web::Controllers::HostTerminalController.new(post).open_page
    post.response.status_code.should eq(409)
    Hotdish::Realtime::HostShell::Tickets.size.should eq(0)
    row = Hotdish::Web::Presenters::HostInventory.rows.find! { |item| item.id == id }
    Hotdish::Web::Controllers::HostsController.new(with_id(shell_context, id)).host_page(row).should contain(%(href="/hosts/#{id}/terminal"))
  end

  it "has no terminal for a host the panel can't reach, like a local host row on a panel in a container" do
    context = with_id(shell_context, 1_i64)
    html = Hotdish::Web::Controllers::HostTerminalController.new(context).confirm_page
    context.response.status_code.should eq(404)
    html.should contain("No terminal for local")
  end

  it "shows the terminal button on the host page only when a shell can be opened" do
    rig = LoopRig.new
    rig.start
    rig.settle
    row = Hotdish::Web::Presenters::HostInventory.rows.find! { |item| item.id == rig.host_id }
    remote_html = Hotdish::Web::Controllers::HostsController.new(with_id(shell_context, rig.host_id)).host_page(row)
    remote_html.should contain(%(href="/hosts/#{rig.host_id}/terminal"))
    local = Hotdish::Web::Presenters::HostInventory.rows.find! { |item| item.local? }
    local_html = Hotdish::Web::Controllers::HostsController.new(with_id(shell_context, local.id)).host_page(local)
    local_html.should_not contain(%(href="/hosts/#{local.id}/terminal"))
  end
end
