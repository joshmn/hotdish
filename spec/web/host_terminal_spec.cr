require "./support/http"
require "../../src/hotdish/web/routes/host_terminal"
require "../../src/hotdish/web/routes/terminal"

Hotdish::Web::Routes::HostTerminal.draw
Hotdish::Web::Routes::Terminal.draw_recordings
Hotdish::Web::Routes::Terminal.draw_pages

class ShellWebHost < VMSpec::StubHost
  def open_root_shell(cols : Int32, rows : Int32) : Hotdish::Realtime::Backend
    raise Hotdish::Host::Error.new("not in web specs")
  end
end

private def unverified_session : WebBrowser
  user_id = Hotdish::Auth.find_user("admin").try(&.id) || Hotdish::Auth.create_user("admin", "correct horse battery")
  token, _ = Hotdish::Auth::Sessions.create(user_id, nil, nil, false)
  browser = WebBrowser.new
  browser.cookie = Hotdish::Auth::CookieSigner.sign(token)
  browser.csrf = Hotdish::Auth::Sessions.find(token).not_nil!.csrf_token
  browser
end

describe "host terminal over HTTP" do
  before_each do
    WebHttp.setup
    Hotdish::Hosts.register(ShellWebHost.new)
    Hotdish::Realtime::HostShell::Tickets.reset!
  end

  it "shows the confirm page to a signed in user" do
    reply = WebBrowser.session.get("/hosts/1/terminal")
    reply.status.should eq(200)
    reply.body.should contain(%(data-confirm-name="local"))
    reply.body.should contain("Open terminal")
  end

  it "offers capture output on a VM's terminal page" do
    WebHttp.vm("web01")
    body = WebBrowser.session.get("/vms/web01/terminal").body
    body.should contain(%(data-terminal-capture>Capture output</button>))
    body.should contain(%(data-capture-name="web01"))
    body.should contain("data-term-shell")
    body.should contain("data-term-expand")
    body.should contain("data-term-fullscreen")
    body.should contain(%(href="/vms/web01/terminal?mode=ssh" target="_blank" rel="noopener" data-term-popout>Pop out</a>))
  end

  it "needs the csrf token and the exact name before it hands out a ticket" do
    browser = WebBrowser.session
    browser.post("/hosts/1/terminal", {"confirm_name" => "local"}, with_csrf: false).status.should eq(403)
    browser.post("/hosts/1/terminal", {"confirm_name" => "Local"}).status.should eq(422)
    Hotdish::Realtime::HostShell::Tickets.size.should eq(0)
    reply = browser.post("/hosts/1/terminal", {"confirm_name" => "local"})
    reply.status.should eq(200)
    reply.body.should contain(%(data-socket-path="/ws/hosts/1/terminal?ticket=))
    reply.body.should contain("js/terminal.js")
    reply.body.should contain(%(data-terminal-capture>Capture output</button>))
    reply.body.should contain(%(data-capture-name="local"))
    reply.body.should contain("data-term-shell")
    reply.body.should contain(%(href="/hosts/1/terminal" target="_blank" rel="noopener" data-term-popout>Pop out</a>))
    Hotdish::Realtime::HostShell::Tickets.size.should eq(1)
  end

  it "refuses api tokens, even full ones" do
    browser = WebBrowser.token
    browser.get("/hosts/1/terminal").status.should eq(403)
    reply = browser.post("/hosts/1/terminal", {"confirm_name" => "local"})
    reply.status.should eq(403)
    reply.body.should contain("api tokens can't open a host terminal")
    Hotdish::Realtime::HostShell::Tickets.size.should eq(0)
  end

  it "sends a session that hasn't finished two factor back to it" do
    browser = unverified_session
    browser.get("/hosts/1/terminal").status.should eq(302)
    browser.post("/hosts/1/terminal", {"confirm_name" => "local"}).status.should eq(303)
    Hotdish::Realtime::HostShell::Tickets.size.should eq(0)
  end

  it "has no terminal for a host that can't open one" do
    Hotdish::Hosts.register(VMSpec::StubHost.new)
    WebBrowser.session.get("/hosts/1/terminal").status.should eq(404)
  end

  it "plays back a host session recording" do
    row = Hotdish::Realtime::Recordings.begin_session("local", "admin", "host", true, 1_i64)
    File.write(row.recording_path.not_nil!, %({"version":2,"width":80,"height":24}\n[0.1,"o","hi"]\n))
    Hotdish::Realtime::Recordings.finish(row.id)
    reply = WebBrowser.session.get("/recordings/#{row.id}")
    reply.status.should eq(200)
    reply.body.should contain("Root shell")
    reply.body.should contain(%(href="/hosts/1"))
    WebBrowser.token.get("/recordings/#{row.id}").status.should eq(403)
  end
end
