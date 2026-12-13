require "./rigs"

describe "agent over real mutual TLS" do
  it "enrolls, connects with its client cert, says hello and answers a request" do
    rig = MtlsRig.new
    begin
      row = Hotdish.db.reader.query_one("SELECT name, kind, cert_fingerprint FROM hosts WHERE id = ?", rig.host_id, as: {String, String, String})
      row[0].should eq("rack")
      row[1].should eq("remote")
      row[2].should eq(Hotdish::Remote::PKI.fingerprint(File.read(Hotdish::Remote::Agent::Files.certificate)))
      rig.link.host_id.should eq(rig.host_id)
      agent = rig.start_agent
      SpecSupport.eventually(10.seconds) { Hotdish.db.reader.query_one("SELECT status FROM hosts WHERE id = ?", rig.host_id, as: String) == "online" }
      host = Hotdish::Hosts.get(rig.host_id)
      host.should be_a(Hotdish::Remote::RemoteHost)
      host.list_domains.first.name.should eq("web01")
      host.exec("web01", ["echo", "tls"], nil, 5.seconds).stdout.should eq("ran echo tls")
      agent.host.calls.should contain("list_domains")
    ensure
      rig.finish
    end
  end

  it "bridges a serial session over a separate stream socket" do
    rig = MtlsRig.new
    begin
      agent = rig.start_agent
      SpecSupport.eventually(10.seconds) { Hotdish.db.reader.query_one("SELECT status FROM hosts WHERE id = ?", rig.host_id, as: String) == "online" }
      from_vm_reader, from_vm_writer = IO.pipe
      to_vm_reader, to_vm_writer = IO.pipe
      agent.host.serial_io = SpecSupport::DuplexIO.new(from_vm_reader, to_vm_writer)
      stream = Hotdish::Hosts.get(rig.host_id).open_serial("web01")
      from_vm_writer.print("login: ")
      from_vm_writer.flush
      buffer = Bytes.new(32)
      count = stream.read(buffer)
      String.new(buffer[0, count]).should eq("login: ")
      stream.write("root\n".to_slice)
      line = to_vm_reader.gets
      line.should eq("root")
      stream.close
    ensure
      rig.finish
    end
  end

  it "gives up on a panel that takes the connection and never answers" do
    rig = MtlsRig.new
    server = TCPServer.new("127.0.0.1", 0)
    spawn do
      if raw = server.accept?
        OpenSSL::SSL::Socket::Server.new(raw, Hotdish::Remote::TLS.server(Hotdish::Remote::PKI.server_cert_path, Hotdish::Remote::PKI.server_key_path, Hotdish::Remote::PKI.ca_path))
        sleep 10.seconds
      end
    end
    begin
      done = Channel(Exception?).new(1)
      spawn do
        Hotdish::Remote::TLS.websocket("127.0.0.1", server.local_address.port, "/agent/control", Hotdish::Remote::TLS.unverified_client, 300.milliseconds)
        done.send(nil)
      rescue error
        done.send(error)
      end
      select
      when error = done.receive
        error.should be_a(IO::TimeoutError)
      when timeout(3.seconds)
        fail "still waiting for an answer"
      end
    ensure
      server.close
      rig.finish
    end
  end

  it "refuses a connection without a client certificate" do
    rig = MtlsRig.new
    begin
      context = Hotdish::Remote::TLS.pinned_client(Hotdish::Remote::Agent::Files.ca)
      expect_raises(Hotdish::Remote::Error, /401/) do
        Hotdish::Remote::TLS.websocket("127.0.0.1", rig.listener.port, "/agent/control", context)
      end
    ensure
      rig.finish
    end
  end

  it "refuses a certificate the panel never issued" do
    rig = MtlsRig.new
    begin
      other_root = SpecSupport.tmpdir
      original = Hotdish::Paths.root
      Hotdish::Paths.root = other_root
      Hotdish::Remote::PKI.ensure_ca
      key = File.join(other_root, "evil.key")
      csr = Hotdish::Remote::PKI.generate_csr(key, "evil")
      cert_path = File.join(other_root, "evil.pem")
      File.write(cert_path, Hotdish::Remote::PKI.sign_agent_csr(csr))
      Hotdish::Paths.root = original
      context = Hotdish::Remote::TLS.pinned_client(Hotdish::Remote::Agent::Files.ca, cert_path, key)
      refused = begin
        Hotdish::Remote::TLS.websocket("127.0.0.1", rig.listener.port, "/agent/control", context)
        nil
      rescue error : OpenSSL::SSL::Error | IO::Error | Hotdish::Remote::Error
        error
      end
      refused.should_not be_nil
      sleep 100.milliseconds
      Hotdish::Remote::Controller.registry.sessions.should be_empty
      Hotdish.db.reader.query_one("SELECT status FROM hosts WHERE id = ?", rig.host_id, as: String).should eq("offline")
    ensure
      rig.finish
    end
  end

  it "stops talking to an agent whose host row was removed" do
    rig = MtlsRig.new
    begin
      Hotdish.db.writer.exec("DELETE FROM hosts WHERE id = ?", rig.host_id)
      context = Hotdish::Remote::Agent::TLSConnector.new(rig.panel_url).context
      expect_raises(Hotdish::Remote::Error, /401/) do
        Hotdish::Remote::TLS.websocket("127.0.0.1", rig.listener.port, "/agent/control", context)
      end
    ensure
      rig.finish
    end
  end

  it "makes the agent trust exactly one controller certificate" do
    rig = MtlsRig.new
    begin
      context = Hotdish::Remote::TLS.pinned_client(Hotdish::Remote::Agent::Files.certificate, Hotdish::Remote::Agent::Files.certificate, Hotdish::Remote::Agent::Files.key, partial_chain: true)
      expect_raises(OpenSSL::SSL::Error) do
        Hotdish::Remote::TLS.websocket("127.0.0.1", rig.listener.port, "/agent/control", context)
      end
    ensure
      rig.finish
    end
  end

  it "uses a token only once and rejects a wrong CA fingerprint" do
    rig = MtlsRig.new
    begin
      token = Hotdish::Remote::Enrollment.create_token("shelf", Hotdish::Audit::Actor.system)
      fake = token.rpartition('.')[0] + "." + ("0" * 64)
      expect_raises(Hotdish::Remote::EnrollmentError, /CA doesn't match/) { Hotdish::Remote::Agent.enroll(rig.panel_url, fake) }
      Hotdish::Remote::Agent.enroll(rig.panel_url, token).host_name.should eq("shelf")
      expect_raises(Hotdish::Remote::EnrollmentError, /already been used/) { Hotdish::Remote::Agent.enroll(rig.panel_url, token) }
    ensure
      rig.finish
    end
  end

  it "asks a connected agent to upgrade to the controller version, sending no url" do
    rig = MtlsRig.new
    job_id = nil
    begin
      agent = rig.start_agent
      received = Channel(String).new(1)
      rig.client.dispatcher.upgrade = ->(version : String) { received.send(version); nil }
      SpecSupport.eventually(10.seconds) { Hotdish.db.reader.query_one("SELECT status FROM hosts WHERE id = ?", rig.host_id, as: String) == "online" }
      Hotdish.db.writer.exec("UPDATE hosts SET agent_version = '0.0.1' WHERE id = ?", rig.host_id)
      job_id = Hotdish::Remote::Controller.upgrade_agent(rig.host_id, Hotdish::Audit::Actor.new("josh"))
      select
      when version = received.receive
        version.should eq(Hotdish::VERSION)
      when timeout(10.seconds)
        fail "the agent was never asked to upgrade"
      end
      Hotdish.db.reader.query_one("SELECT actor FROM audit_log WHERE action = 'host.upgrade_agent'", as: String).should eq("josh")
    ensure
      job_id.try { |id| Hotdish::Jobs.cancel(id) }
      rig.finish
    end
  end

  it "starts the listener from settings and stops it" do
    SpecSupport.remote_paths
    SpecSupport.real_shell
    Hotdish::Remote::Controller.reset!
    Hotdish::Settings.set("agent.listen", "127.0.0.1:0")
    Hotdish::Remote::Controller.start
    port = Hotdish::Remote::Controller.listener.not_nil!.port
    port.should be > 0
    Hotdish::Remote::Controller.stop
    Hotdish::Remote::Controller.reset!
    Hotdish::Runtime.stop!
    Hotdish::Runtime.reset!
  end
end
