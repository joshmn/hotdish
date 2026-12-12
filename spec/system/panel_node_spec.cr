require "../spec_helper"
require "../auth/route_support"
require "../../src/hotdish/tailscale/**"

private alias Node = Hotdish::Tailscale::PanelNode

private def status_json(backend : String, host : String = "hotdish", dns : String = "hotdish.tail1.ts.net.", https : Bool = true) : String
  {BackendState: backend, TailscaleIPs: ["100.64.0.9"], Self: {HostName: host, DNSName: dns}, CertDomains: https ? ["hotdish.tail1.ts.net"] : nil}.to_json
end

private def runner : SpecSupport::FakeRunner
  Hotdish::Shell.runner.as(SpecSupport::FakeRunner)
end

private def answer(*args : String, stdout : String = "") : Nil
  runner.on("tailscale", ["--socket=#{Node.socket}"] + args.to_a, stdout: stdout)
end

private def ran?(*args : String) : Bool
  expected = ["--socket=#{Node.socket}"] + args.to_a
  runner.calls.any? { |call| call.command == "tailscale" && call.args[0, expected.size]? == expected }
end

private def joined(backend : String = "Running", **options) : Nil
  Dir.mkdir_p(Node.directory)
  answer("status", stdout: status_json(backend, **options))
  answer("serve")
  answer("set")
  answer("logout")
  answer("up")
end

private def panel_device(online : Bool) : Hotdish::Tailscale::Device
  SpecSupport::FakeTailscale.device("panel-device", "hotdish", ["100.64.0.9"], online)
end

describe Hotdish::Tailscale::PanelNode do
  launches = 0

  before_each do
    launches = 0
    Node.launcher = -> { launches += 1; nil.as(Process?) }
    Node.finder = ->(_name : String) { true }
    Node.configure("127.0.0.1", 8040)
  end

  it "does nothing without an oauth client" do
    Node.tick
    launches.should eq(0)
    Dir.exists?(Node.directory).should be_false
    Node.state.phase.off?.should be_true
  end

  it "starts tailscaled once there is an oauth client" do
    SpecSupport::FakeTailscale.install
    Node.tick
    launches.should eq(1)
    File.info(Node.directory).permissions.value.should eq(0o700)
    Node.state.phase.working?.should be_true
  end

  it "joins with a single-use key and doesn't leave it on disk" do
    client = SpecSupport::FakeTailscale.install
    joined("NeedsLogin")
    Node.tick
    client.minted.should eq(["hotdish panel"])
    ran?("up", "--reset", "--auth-key=file:#{File.join(Node.directory, "join.key")}", "--hostname=hotdish").should be_true
    File.exists?(File.join(Node.directory, "join.key")).should be_false
    runner.calls.none?(&.args.any?(&.includes?("tskey"))).should be_true
  end

  it "serves the panel and reports its address" do
    SpecSupport::FakeTailscale.install
    joined
    Node.configure("0.0.0.0", 9000)
    2.times { Node.tick }
    ran?("serve", "--bg", "--https=443", "http://127.0.0.1:9000").should be_true
    runner.calls.count(&.args.includes?("--bg")).should eq(1)
    Node.state.url.should eq("https://hotdish.tail1.ts.net")
    Node.host?.should eq("hotdish.tail1.ts.net")
  end

  it "keeps serving after the oauth client is removed" do
    joined
    Node.tick
    Node.state.phase.ready?.should be_true
  end

  it "points at the https switch and keeps checking often" do
    SpecSupport::FakeTailscale.install
    joined(https: false)
    5.times { Node.tick }
    Node.state.phase.blocked?.should be_true
    Node.state.link.should eq(Node::HTTPS_PAGE)
    Node.pause.should eq(Node::READY_PAUSE)
    ran?("serve").should be_false
  end

  it "backs off when tailscale refuses" do
    SpecSupport::FakeTailscale.install
    Dir.mkdir_p(Node.directory)
    answer("status", stdout: status_json("NeedsLogin"))
    4.times { Node.tick }
    Node.state.phase.blocked?.should be_true
    Node.pause.should be > 1.minute
  end

  it "renames the device when the name changes" do
    SpecSupport::FakeTailscale.install
    joined
    Hotdish::Settings.set("tailscale.panel_name", "panel")
    Node.tick
    ran?("set", "--hostname=panel").should be_true
  end

  it "takes the name back from an offline copy but never from a running one" do
    Hotdish::Settings.set(Node::IPS_KEY, "100.64.0.9")
    client = SpecSupport::FakeTailscale.install([panel_device(true)])
    joined("NeedsLogin")
    Node.tick
    Node.state.phase.blocked?.should be_true
    client.deleted.should be_empty
    client.minted.should be_empty
    client.devices = [panel_device(false)]
    Node.tick
    client.deleted.should eq(["panel-device"])
    client.minted.size.should eq(1)
  end

  it "leaves the tailnet when it's turned off" do
    client = SpecSupport::FakeTailscale.install([panel_device(true)])
    joined
    Node.tick
    Hotdish::Settings.set(Node::ADDRESS_KEY, "false")
    Node.tick
    ran?("logout").should be_true
    client.deleted.should eq(["panel-device"])
    Dir.exists?(Node.directory).should be_false
    Node.host?.should be_nil
  end

  it "keeps the device when the panel moved away" do
    client = SpecSupport::FakeTailscale.install([panel_device(true)])
    joined
    Node.tick
    Hotdish::Settings.set("panel.moved_to", "other")
    Node.tick
    client.deleted.should be_empty
    Node.state.phase.off?.should be_true
  end

  it "says so when tailscale isn't installed or the panel isn't on loopback" do
    SpecSupport::FakeTailscale.install
    Node.finder = ->(_name : String) { false }
    Node.tick
    Node.state.message.should contain("isn't installed")
    Node.finder = ->(_name : String) { true }
    Node.configure("100.64.0.1", 8040)
    Node.tick
    Node.state.message.should contain("127.0.0.1")
    launches.should eq(0)
  end

  it "gives hosts the machine's own address instead of the panel's" do
    Hotdish::Settings.set(Node::HOST_KEY, "hotdish.tail1.ts.net")
    Hotdish::Settings.set("agent.listen", "100.64.0.1:8041")
    Hotdish::Remote.dial_host("hotdish.tail1.ts.net").should eq("100.64.0.1")
    Hotdish::Remote.dial_host("tower.tail1.ts.net:8443").should eq("tower.tail1.ts.net")
    Hotdish::Settings.set("agent.listen", "0.0.0.0:8041")
    Hotdish::Remote.dial_host("hotdish.tail1.ts.net").should eq("")
  end

  it "stays off on upgrade for panels that already had an oauth client" do
    sql = File.read(File.join(__DIR__, "../../db/migrations/108_panel_tailnet_address.sql"))
    Hotdish.db.writer.exec(sql)
    Hotdish::Settings.bool(Node::ADDRESS_KEY).should be_true
    Hotdish::Settings.set("tailscale.oauth_client_id", "abc")
    Hotdish.db.writer.exec(sql)
    Hotdish::Settings.bool(Node::ADDRESS_KEY).should be_false
  end

  it "shows the address on the tailscale page" do
    joined
    Node.tick
    browser = signed_in_browser
    page = browser.get("/system/integrations/tailscale").body
    page.should contain("https://hotdish.tail1.ts.net")
  end
end
