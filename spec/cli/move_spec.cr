require "../spec_helper"
require "../../src/hotdish"
require "./support/capture"

class SshFlipRunner < Hotdish::Shell::Runner
  getter calls = [] of Array(String)
  @converged = false

  def run(command : String, args : Array(String), input : String?, env : Hash(String, String)?) : Hotdish::Shell::Result
    @calls << args
    output = if args.includes?("converge")
               @converged = true
               "ran update step 001-tailscale-ssh\nconverged\n"
             elsif args.last == "status"
               @converged ? "on\n" : "off\n"
             else
               "off\n"
             end
    Hotdish::Shell::Result.new(command, args, output, "", 0, 0.seconds)
  end
end

def enrolled_agent(url : String = "https://old.example:8041") : Nil
  root = SpecSupport.tmpdir
  Hotdish::Paths.root = root
  Hotdish::Paths.etc = File.join(root, "etc")
  files = Hotdish::Remote::Agent::Files
  Dir.mkdir_p(files.dir)
  Dir.mkdir_p(Hotdish::Paths.etc)
  [files.key, files.certificate, files.controller].each { |path| File.write(path, "x") }
  files.save_link(Hotdish::Remote::Agent::Link.new(url, 2_i64, "rack"))
end

def repoint(url : String, probe : String? = nil, root : Bool = true) : {Int32, String, Array(String)}
  restarted = [] of String
  Hotdish::CLI::Repoint.probe = ->(_url : String) : String? { probe }
  Hotdish::CLI::Repoint.root = -> { root }
  Hotdish::CLI::Repoint.restart = -> { restarted << "restart"; true }
  code, output = CLISupport.capture { Hotdish::CLI::Repoint.run(Hotdish::CLI::Args.repoint([url])) }
  {code, output, restarted}
end

describe "hotdish agent repoint" do
  after_each do
    Hotdish::CLI::Repoint.probe = ->(url : String) : String? { Hotdish::CLI::Repoint.check(url) }
    Hotdish::CLI::Repoint.root = -> { Hotdish::CLI::Privilege.root? }
  end

  it "saves the new address with the old one as a backup, updates config.yml and restarts" do
    enrolled_agent
    File.write(Hotdish::Paths.config_file, "role: agent\npanel_url: https://old.example:8041\n")
    code, output, restarted = repoint("new.example.com")
    code.should eq(0)
    output.should contain("the panel answered at https://new.example.com:8041")
    output.should contain("restarted hotdish")
    restarted.should eq(["restart"])
    link = Hotdish::Remote::Agent::Files.load_link.not_nil!
    link.panel_url.should eq("https://new.example.com:8041")
    link.fallback_urls.should eq(["https://old.example:8041"])
    link.dial_urls(Hotdish::Config.load.panel_url).first.should eq("https://new.example.com:8041")
    File.read(Hotdish::Paths.config_file).should eq("role: agent\npanel_url: https://new.example.com:8041\n")
  end

  it "saves it anyway when the new address doesn't answer yet, and tells you" do
    enrolled_agent
    _, output, _ = repoint("https://203.0.113.10:9443", "connection refused")
    output.should contain("couldn't reach the panel at https://203.0.113.10:9443 right now (connection refused)")
    Hotdish::Remote::Agent::Files.load_link.not_nil!.panel_url.should eq("https://203.0.113.10:9443")
  end

  it "refuses an address that answers with a different panel's certificate" do
    enrolled_agent
    expect_raises(Hotdish::CLI::Failure, /isn't the panel this host belongs to/) { repoint("evil.example", Hotdish::CLI::Repoint::WRONG_PANEL) }
    Hotdish::Remote::Agent::Files.load_link.not_nil!.panel_url.should eq("https://old.example:8041")
  end

  it "doesn't restart or touch config.yml without root, and says how to finish" do
    enrolled_agent
    File.write(Hotdish::Paths.config_file, "panel_url: https://old.example:8041\n")
    _, output, restarted = repoint("new.example.com", root: false)
    restarted.should be_empty
    output.should contain("sudo systemctl restart hotdish")
    File.read(Hotdish::Paths.config_file).should contain("old.example")
  end

  it "explains when this machine isn't a server added to a panel" do
    Hotdish::Paths.root = SpecSupport.tmpdir
    expect_raises(Hotdish::CLI::Failure, /nothing to repoint/) { repoint("new.example.com") }
  end

  it "takes exactly one address" do
    expect_raises(Hotdish::CLI::UsageError) { Hotdish::CLI::Args.repoint([] of String) }
    Hotdish::CLI::Args.repoint(["x", "--no-restart"]).restart.should be_false
  end
end

describe "importing a panel" do
  it "restores config.yml when there is none, and lists what differs when there is" do
    dir = SpecSupport.tmpdir
    exported = File.join(dir, "old.yml")
    File.write(exported, "listen: 127.0.0.1\nport: 9000\nrole: all\nhost_driver: local\n")
    current = File.join(dir, "config.yml")
    Hotdish::CLI::Importer.config_notes(exported, current).should eq(["no config.yml here yet, so the export's was copied in"])
    File.read(current).should contain("port: 9000")
    Hotdish::CLI::Importer.config_notes(exported, current).should be_empty
    File.write(current, "listen: 127.0.0.1\nport: 8040\nrole: controller\nhost_driver: local\n")
    notes = Hotdish::CLI::Importer.config_notes(exported, current)
    notes.first.should contain("port was 9000, now 8040, role was all, now controller")
    notes.should contain("the old panel ran vms too, and this one won't until role is all")
    Hotdish::CLI::Importer.config_notes(File.join(dir, "missing.yml"), current).should be_empty
  end

  it "puts the panel's certificate in the recovery kit so an s3 rebuild keeps servers" do
    root = SpecSupport.tmpdir
    Hotdish::Paths.root = root
    Hotdish::Paths.etc = File.join(root, "etc")
    Hotdish::Shell.runner = Hotdish::Shell::ProcessRunner.new
    Hotdish::Keys.ensure!
    Hotdish::Remote::PKI.ensure_server
    kit = JSON.parse(String.new(Hotdish::Kit.open(Hotdish::Keys.recovery_kit("correct horse battery"), "correct horse battery")))
    kit["panel_server_cert"].as_s.should eq(File.read(Hotdish::Remote::PKI.server_cert_path))
    kit["panel_server_key"].as_s.should eq(File.read(Hotdish::Remote::PKI.server_key_path))
    kit["panel_ca"].as_s.should eq(File.read(Hotdish::Remote::PKI.ca_path))
    kit["panel_ca_key"].as_s.should eq(File.read(Hotdish::Remote::PKI.ca_key_path))
  end
end

describe "update steps on the panel's own machine" do
  it "runs them on start only for an all-in-one panel with a real host" do
    config = Hotdish::Config.new
    config.host_driver = "fake"
    Hotdish::Server.converge_local(config).should be_false
    config.host_driver = "local"
    Hotdish::Server.converge_local(config).should be_true
    config.role = Hotdish::Role::Controller
    Hotdish::Server.converge_local(config).should be_false
    config.role = Hotdish::Role::Agent
    Hotdish::Server.converge_local(config).should be_false
  end

  it "runs the helper once per version and turns tailscale ssh back off if a step turned it on" do
    root = SpecSupport.tmpdir
    Hotdish::Paths.root = root
    Dir.mkdir_p(File.join(root, "host"))
    helper = File.join(root, "hotdish-helper")
    File.write(helper, "")
    ENV["HOTDISH_HELPER"] = helper
    begin
      runner = SshFlipRunner.new
      Hotdish::Shell.runner = runner
      Hotdish::Converge.run_once(keep_tailscale_ssh: true).should be_true
      runner.calls.should eq([["-n", helper, "tailscale-ssh", "status"], ["-n", helper, "converge"], ["-n", helper, "tailscale-ssh", "status"], ["-n", helper, "tailscale-ssh", "off"]])
      File.read(Hotdish::Converge.marker).should eq(Hotdish::VERSION)
      runner.calls.clear
      Hotdish::Converge.run_once(keep_tailscale_ssh: true).should be_false
      runner.calls.should be_empty
      File.write(Hotdish::Converge.marker, "0.0.1")
      Hotdish::Converge.run_once.should be_true
      runner.calls.should eq([["-n", helper, "converge"]])
    ensure
      ENV.delete("HOTDISH_HELPER")
    end
  end
end
