require "./rigs"
require "../../src/hotdish/remote/move"
require "../../src/hotdish/cli/importer"
require "../../src/hotdish/cli/repoint"

alias AgentLink = Hotdish::Remote::Agent::Link
alias AgentFiles = Hotdish::Remote::Agent::Files

def online_count : Int64
  Hotdish.db.reader.query_one("SELECT COUNT(*) FROM hosts WHERE kind = 'remote' AND status = 'online'", as: Int64)
end

def copy_dir(from : String, to : String) : Nil
  Dir.mkdir_p(to)
  Dir.each_child(from) { |child| File.copy(File.join(from, child), File.join(to, child)) if File.file?(File.join(from, child)) }
end

def foreign_server(names : String) : {String, OpenSSL::SSL::Context::Server}
  SpecSupport.real_shell
  root = SpecSupport.tmpdir
  original = Hotdish::Paths.root
  Hotdish::Paths.root = root
  begin
    Hotdish::Remote::PKI.ensure_ca
    key = File.join(root, "server.key")
    cert = File.join(root, "server.pem")
    Hotdish::Remote::PKI.generate_key(key)
    Hotdish::Remote::PKI.with_tmp do |tmp|
      csr = File.join(tmp, "server.csr")
      config = Hotdish::Remote::PKI.request_config(tmp, "elsewhere", false)
      Hotdish::Remote::PKI.openssl(["req", "-new", "-key", key, "-config", config, "-sha256", "-out", csr])
      Hotdish::Remote::PKI.sign(csr, cert, "basicConstraints = CA:FALSE\nkeyUsage = critical,digitalSignature\nextendedKeyUsage = serverAuth\nsubjectAltName = #{names}\n", 30, tmp)
    end
    context = OpenSSL::SSL::Context::Server.insecure
    context.certificate_chain = cert
    context.private_key = key
    {cert, context}
  ensure
    Hotdish::Paths.root = original
  end
end

def serve_once(context : OpenSSL::SSL::Context::Server) : Int32
  server = TCPServer.new("127.0.0.1", 0)
  port = server.local_address.port
  spawn do
    if client = server.accept?
      begin
        ssl = OpenSSL::SSL::Socket::Server.new(client, context, sync_close: true)
        ssl.print("panel\n")
        ssl.flush
        ssl.close
      rescue
      end
    end
    server.close
  end
  port
end

describe "the panel's address on the agent" do
  it "dials the enrolled address and config.yml as before until the panel moves" do
    link = AgentLink.new("https://old:8041", 2_i64, "rack")
    link.dial_urls("https://configured:8041").should eq(["https://configured:8041", "https://old:8041"])
    link.dial_urls(nil).should eq(["https://old:8041"])
  end

  it "puts the new address first after a move and keeps the old ones as backups" do
    link = AgentLink.new("https://old:8041", 2_i64, "rack")
    moved = link.repoint("https://new:8041", "https://configured:8041")
    moved.moved.should be_true
    moved.panel_url.should eq("https://new:8041")
    moved.dial_urls("https://configured:8041").should eq(["https://new:8041", "https://configured:8041", "https://old:8041"])
    again = moved.repoint("https://newer:8041", "https://new:8041")
    again.fallback_urls.should eq(["https://new:8041", "https://configured:8041", "https://old:8041"])
    again.repoint("https://x:8041").fallback_urls.size.should eq(AgentLink::MAX_FALLBACKS)
    AgentLink.from_json(%({"panel_url":"https://old:8041","host_id":2,"host_name":"rack"})).moved.should be_false
  end

  it "saves a pushed address and points a live connector at it" do
    SpecSupport.remote_paths
    AgentFiles.save_link(AgentLink.new("https://old:8041", 2_i64, "rack"))
    connector = Hotdish::Remote::Agent::TLSConnector.new(["https://old:8041"])
    saved = Hotdish::Remote::Agent.repoint("panel.example.com", connector, nil)
    saved.panel_url.should eq("https://panel.example.com:8041")
    AgentFiles.load_link.not_nil!.fallback_urls.should eq(["https://old:8041"])
    connector.urls.should eq(["https://panel.example.com:8041", "https://old:8041"])
    expect_raises(Hotdish::Remote::Error) { Hotdish::Remote::Agent.repoint("not a host", connector, nil) }
  end
end

describe "moving the panel" do
  it "tells a connected agent the new address and leaves offline ones with a command" do
    SpecSupport.remote_paths
    rig = LoopRig.new
    AgentFiles.save_link(AgentLink.new("https://old:8041", rig.host_id, "rack"))
    rig.start
    rig.settle
    SpecSupport.add_remote_host("shelf")
    url, outcomes = Hotdish::Remote::Move.run("203.0.113.10", Hotdish::Audit::Actor.new("josh"), rig.registry)
    url.should eq("https://203.0.113.10:8041")
    outcomes.map { |outcome| {outcome.name, outcome.state} }.should eq([{"rack", "moved"}, {"shelf", "offline"}])
    AgentFiles.load_link.not_nil!.panel_url.should eq(url)
    AgentFiles.load_link.not_nil!.fallback_urls.should eq(["https://old:8041"])
    Hotdish::Settings.string("agent.public_url").should eq(url)
    Hotdish::Settings.list("agent.tls_names").should contain("203.0.113.10")
    Hotdish::Remote::Move.command(url).should eq("sudo hotdish agent repoint https://203.0.113.10:8041")
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM audit_log WHERE action = 'panel.move'", as: Int64).should eq(1)
  end

  it "tells the user to update an agent that doesn't know the new method" do
    rig = LoopRig.new
    rig.start
    rig.settle
    rig.agent.client.dispatcher.repoint = ->(_url : String) { raise Hotdish::Host::Error.new("unknown method set_panel_url"); AgentLink.new("", 0_i64, "") }
    outcomes = Hotdish::Remote::Move.push("https://203.0.113.10:8041", rig.registry)
    outcomes.size.should eq(1)
    outcomes.first.state.should eq(Hotdish::Remote::Move::UPDATE)
    outcomes.first.message.should contain("Press Upgrade agent under Agent on its Maintenance tab")
    expect_raises(Hotdish::Remote::RemoteHost::OutdatedAgent, /update rack first/) { rig.remote.set_panel_url("https://x:8041") }
  end

  it "refuses an address that isn't one, with a plain message" do
    expect_raises(Hotdish::Remote::Error, /doesn't look like/) { Hotdish::Remote::Move.run("not a host", Hotdish::Audit::Actor.new("josh")) }
    Hotdish::Settings.string("agent.public_url").should eq("")
  end

  it "adds the new name to the certificate names without replacing the pinned certificate" do
    rig = MtlsRig.new
    begin
      before = File.read(Hotdish::Remote::PKI.server_cert_path)
      Hotdish::Remote::Move.run("moved.example.com", Hotdish::Audit::Actor.new("josh"))
      Hotdish::Remote::PKI.ensure_server(Hotdish::Settings.list("agent.tls_names"))
      File.read(Hotdish::Remote::PKI.server_cert_path).should eq(before)
      File.read(AgentFiles.controller).should eq(before)
    ensure
      rig.finish
    end
  end
end

describe "agents and the panel's certificate" do
  it "doesn't check the address against the certificate's names, only the pinned certificate" do
    cert, context = foreign_server("DNS:elsewhere.example")
    port = serve_once(context)
    client = Hotdish::Remote::TLS.pinned_client(cert, partial_chain: true)
    socket = Hotdish::Remote::TLS.socket("127.0.0.1", port, client)
    socket.gets.should eq("panel")
    socket.close
  end

  it "checks a repoint address against the pinned certificate" do
    rig = MtlsRig.new
    begin
      Hotdish::CLI::Repoint.check(rig.panel_url).should be_nil
      _, context = foreign_server("DNS:panel.example")
      port = serve_once(context)
      Hotdish::CLI::Repoint.check("https://127.0.0.1:#{port}").should eq(Hotdish::CLI::Repoint::WRONG_PANEL)
      dead = TCPServer.new("127.0.0.1", 0)
      dead_port = dead.local_address.port
      dead.close
      Hotdish::CLI::Repoint.check("https://127.0.0.1:#{dead_port}").should_not be_nil
      Hotdish::CLI::Repoint.check("https://127.0.0.1:#{dead_port}").should_not eq(Hotdish::CLI::Repoint::WRONG_PANEL)
    ensure
      rig.finish
    end
  end

  it "falls back to the old address when the new one doesn't answer" do
    rig = MtlsRig.new
    begin
      dead = TCPServer.new("127.0.0.1", 0)
      dead_port = dead.local_address.port
      dead.close
      connector = Hotdish::Remote::Agent::TLSConnector.new(["https://127.0.0.1:#{dead_port}", rig.panel_url])
      transport = connector.control
      connector.current_url.should eq(rig.panel_url)
      transport.close
      broken = Hotdish::Remote::Agent::TLSConnector.new(["https://127.0.0.1:#{dead_port}"])
      expect_raises(Hotdish::Remote::Error, /couldn't reach the panel/) { broken.control }
    ensure
      rig.finish
    end
  end

  it "keeps the panel certificate through an export and import, and the agent reconnects" do
    rig = MtlsRig.new
    agent_keys = SpecSupport.tmpdir
    bundle = File.join(SpecSupport.tmpdir, "hotdish.tar.age")
    pinned = File.read(Hotdish::Remote::PKI.server_cert_path)
    ca = File.read(Hotdish::Remote::PKI.ca_path)
    begin
      rig.start_agent
      SpecSupport.eventually(10.seconds) { online_count == 1 }
      Dir.mkdir_p(Hotdish::Paths.etc)
      File.write(Hotdish::Paths.secret_key, "ab" * 32 + "\n", perm: 0o600)
      Hotdish::Remote::Export.write(bundle, "correct horse")
      copy_dir(AgentFiles.dir, agent_keys)
    ensure
      rig.finish
    end

    SpecSupport.remote_paths
    Hotdish::Remote::PKI.ensure_server
    File.read(Hotdish::Remote::PKI.server_cert_path).should_not eq(pinned)
    staging = SpecSupport.tmpdir
    Hotdish::Remote::Export.import(bundle, "correct horse", staging)
    Hotdish::Remote::Export.panel_identity?(staging).should be_true
    Hotdish::CLI::Importer.place(staging)
    File.read(Hotdish::Remote::PKI.server_cert_path).should eq(pinned)
    File.read(Hotdish::Remote::PKI.ca_path).should eq(ca)
    copy_dir(agent_keys, AgentFiles.dir)

    Hotdish.db.writer.exec("UPDATE hosts SET status = 'offline'")
    Hotdish::Remote::Controller.reset!
    Hotdish::Remote::PKI.ensure_server(["moved.example.com"])
    File.read(Hotdish::Remote::PKI.server_cert_path).should eq(pinned)
    Hotdish::Remote::Controller.wire
    listener = Hotdish::Remote::Listener.new("127.0.0.1", 0, Hotdish::Remote::TLS.server(Hotdish::Remote::PKI.server_cert_path, Hotdish::Remote::PKI.server_key_path, Hotdish::Remote::PKI.ca_path), Hotdish::Remote::Controller.registry, Hotdish::Remote::Controller.liveness).start
    begin
      link = AgentFiles.load_link.not_nil!
      agent = SpecSupport::AgentRig.new(link.host_id, "rack")
      connector = Hotdish::Remote::Agent::TLSConnector.new(["https://127.0.0.1:#{listener.port}"])
      client = Hotdish::Remote::Agent.build(agent.host, link, agent.database, agent.box, connector, agent.notifier)
      spawn { client.serve(connector.control) }
      SpecSupport.eventually(10.seconds) { online_count == 1 }
      Hotdish::Hosts.get(link.host_id).list_domains.first.name.should eq("web01")
    ensure
      listener.close
      Hotdish::Remote::Controller.reset!
    end
  end
end
