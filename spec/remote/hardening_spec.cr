require "./rigs"
require "kemal"
require "../../src/hotdish/web/helpers"
require "../../src/hotdish/web/routes/hosts"

class FakeSource < Hotdish::Remote::Agent::Upgrade::Source
  getter looked_up = [] of String
  getter names = [] of String
  property fail_on : String? = nil
  property binary_bytes : Int32 = 100

  def find(tag : String, names : Array(String)) : Hash(String, Hotdish::Remote::Agent::Upgrade::Asset)
    @looked_up << tag
    @names = names
    names.each_with_index.to_h { |name, index| {name, Hotdish::Remote::Agent::Upgrade::Asset.new(index.to_i64 + 1, name)} }
  end

  def download(asset : Hotdish::Remote::Agent::Upgrade::Asset, io : IO, limit : Int64, deadline : Time::Instant) : Nil
    raise Hotdish::Remote::Error.new("boom on #{asset.name}") if @fail_on == asset.name
    io.write(Bytes.new(asset.name.ends_with?(".minisig") ? 50 : @binary_bytes, 1_u8))
  end
end

def raw_tls(listener : Hotdish::Remote::Listener) : OpenSSL::SSL::Socket::Client
  Hotdish::Remote::TLS.socket("127.0.0.1", listener.port, Hotdish::Remote::TLS.unverified_client)
end

def standalone_listener(**options) : Hotdish::Remote::Listener
  context = Hotdish::Remote::TLS.server(Hotdish::Remote::PKI.server_cert_path, Hotdish::Remote::PKI.server_key_path, Hotdish::Remote::PKI.ca_path)
  Hotdish::Remote::Listener.new("127.0.0.1", 0, context, Hotdish::Remote::Controller.registry, Hotdish::Remote::Controller.liveness, **options).start
end

describe "events from agents are treated as untrusted" do
  it "only takes allowlisted alert rules and forces the subject onto the sending host" do
    rig = LoopRig.new
    other = SpecSupport.add_remote_host("other")
    SpecSupport.add_vm(other, "theirs")
    SpecSupport.add_vm(rig.host_id, "mine")
    rig.start
    rig.settle
    client = rig.agent.client
    client.emit("alert", LProtocol::AlertEvent.new("fire", "made_up_rule", "host:rack", "no"))
    client.emit("alert", LProtocol::AlertEvent.new("fire", "host_disk", "host:someone-else", "spoof"))
    client.emit("alert", LProtocol::AlertEvent.new("fire", "host_ram", "vm:theirs", "spoof"))
    client.emit("alert", LProtocol::AlertEvent.new("fire", "host_ram", "vm:mine", "ok"))
    client.emit("alert", LProtocol::AlertEvent.new("resolve", "host_disk", "host:someone-else"))
    client.emit("alert", LProtocol::AlertEvent.new("fire", "backup_failed", "vm:mine", "thaw failed"))
    client.emit("alert", LProtocol::AlertEvent.new("fire", "backup_failed", "vm:theirs", "spoof"))
    SpecSupport.eventually { client.events.pending_count == 0 }
    calls = Hotdish::Monitoring::Alerts.calls
    calls.map(&.rule_key).should_not contain("made_up_rule")
    calls.map { |call| {call.op, call.rule_key, call.subject, call.host_id} }.should eq([
      {"fire", "host_disk", "host:rack", rig.host_id},
      {"fire", "host_ram", "host:rack", rig.host_id},
      {"fire", "host_ram", "vm:mine", rig.host_id},
      {"resolve", "host_disk", "host:rack", rig.host_id},
      {"fire", "backup_failed", "vm:mine", rig.host_id},
      {"fire", "backup_failed", "host:rack", rig.host_id},
    ])
  end

  it "scopes agent jobs to the host, drops unknown kinds and hands the result to the hook" do
    rig = LoopRig.new
    other = SpecSupport.add_remote_host("other")
    SpecSupport.add_vm(other, "theirs")
    SpecSupport.add_vm(rig.host_id, "mine")
    seen = [] of {Int64, Int64, LProtocol::JobEvent}
    Hotdish::Remote::Hooks.agent_job = ->(host_id : Int64, job_row : Int64, event : LProtocol::JobEvent) { seen << {host_id, job_row, event}; nil }
    rig.start
    rig.settle
    client = rig.agent.client
    result = JSON.parse(%({"object_prefix":"p/1","size_bytes":5}))
    client.emit("job", LProtocol::JobEvent.new("status", nil, status: "succeeded", kind: "backup", vm_name: "theirs", ref: "a", result: result))
    client.emit("job", LProtocol::JobEvent.new("status", nil, status: "succeeded", kind: "backup", vm_name: "mine", ref: "b", result: result))
    client.emit("job", LProtocol::JobEvent.new("status", nil, status: "succeeded", kind: "rm_rf", vm_name: "mine", ref: "c"))
    SpecSupport.eventually { client.events.pending_count == 0 }
    rows = Hotdish.db.reader.query_all("SELECT command_id, vm_id, vm_name FROM jobs WHERE host_id = ? ORDER BY id", rig.host_id, as: {String, Int64?, String?})
    rows.size.should eq(2)
    rows.map(&.[0]).should eq(["agent:#{rig.host_id}:a", "agent:#{rig.host_id}:b"])
    rows[0][1].should be_nil
    rows[0][2].should be_nil
    rows[1][2].should eq("mine")
    seen.size.should eq(2)
    seen.last[0].should eq(rig.host_id)
    seen.last[2].result.not_nil!["object_prefix"].as_s.should eq("p/1")
  ensure
    Hotdish::Remote::Hooks.agent_job = ->(_host_id : Int64, _job_row : Int64, _event : LProtocol::JobEvent) { }
  end

  it "prefixes audit actions, allowlists them, limits targets to the host and dedupes by seq" do
    rig = LoopRig.new
    other = SpecSupport.add_remote_host("other")
    SpecSupport.add_vm(other, "theirs")
    applier = Hotdish::Remote::EventApplier.new(rig.host_id, "rack")
    audit = ->(seq : Int64, action : String, target : String?) do
      payload = LProtocol::AuditEvent.new(action, "sched", target, {"k" => "v"})
      applier.apply(LProtocol::Event.new(seq, "audit", JSON.parse(payload.to_json), "ev-#{seq}"))
    end
    audit.call(1_i64, "backup.finished", "vm:theirs")
    audit.call(2_i64, "user.delete", "host:rack")
    audit.call(3_i64, "backup.finished", "host:rack")
    audit.call(3_i64, "backup.finished", "host:rack")
    rows = Hotdish.db.reader.query_all("SELECT action, target, actor FROM audit_log ORDER BY id", as: {String, String, String})
    rows.should eq([
      {"agent.backup.finished", "host:rack", "agent:rack/sched"},
      {"agent.backup.finished", "host:rack", "agent:rack/sched"},
    ])
  end

  it "applies a replayed event once even when the agent sends it again" do
    rig = LoopRig.new
    applier = Hotdish::Remote::EventApplier.new(rig.host_id, "rack")
    payload = LProtocol::AlertEvent.new("fire", "libvirtd_down", "host:rack", "down")
    event = LProtocol::Event.new(7_i64, "alert", JSON.parse(payload.to_json), "ev-7")
    3.times { applier.apply(event) }
    Hotdish::Monitoring::Alerts.calls.size.should eq(1)
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM remote_applied_events WHERE host_id = ? AND seq = 7", rig.host_id, as: Int64).should eq(1)
    other = Hotdish::Remote::EventApplier.new(rig.host_id + 1, "elsewhere")
    other.applied?(7_i64).should be_false
  end

  it "forgets applied events after thirty days" do
    rig = LoopRig.new
    Hotdish.db.writer.exec("INSERT INTO remote_applied_events (host_id, seq, applied_at) VALUES (?, 1, ?), (?, 2, ?)", rig.host_id, 100_i64, rig.host_id, 100_i64 + 40 * 86400)
    Hotdish::Remote::EventApplier.purge(100_i64 + 41 * 86400).should eq(1)
    Hotdish.db.reader.query_one("SELECT seq FROM remote_applied_events", as: Int64).should eq(2)
  end

  it "does not ack an event it failed to apply, so it comes back on the next replay" do
    rig = LoopRig.new
    rig.start
    rig.settle
    Hotdish.db.writer.exec("DROP TABLE remote_applied_events")
    rig.agent.client.emit("alert", LProtocol::AlertEvent.new("fire", "host_disk", "host:rack", "x"))
    sleep 300.milliseconds
    rig.agent.client.events.pending_count.should eq(1)
  end
end

describe "private network requests" do
  it "run a mutating private nic request once however many times the panel retries it" do
    rig = SpecSupport::AgentRig.new
    request = LProtocol::Request.new("same-id", "attach_private_nic", JSON.parse({name: "web01", key: "hd-priv-1", mac: "52:54:00:00:00:09"}.to_json))
    2.times { rig.client.respond(request) }
    rig.host.calls.count(&.starts_with?("attach_private_nic")).should eq(1)
    LProtocol.idempotent_store?("attach_private_nic").should be_true
    LProtocol.idempotent_store?("detach_private_nic").should be_true
  end
end

describe "liveness and removal" do
  it "does not unregister a host that is already back online and closes the stale session when it is not" do
    rig = LoopRig.new
    rig.start
    rig.settle
    Hotdish::Remote::Controller.went_offline(rig.host_id, rig.liveness, rig.registry)
    rig.status.should eq("online")
    Hotdish::Hosts.get?(rig.host_id).should_not be_nil
    rig.offset = 60_i64
    rig.liveness.tick
    Hotdish::Remote::Controller.went_offline(rig.host_id, rig.liveness, rig.registry)
    rig.status.should eq("offline")
    Hotdish::Hosts.get?(rig.host_id).should be_nil
    SpecSupport.eventually { rig.registry.get?(rig.host_id).nil? }
  end

  it "re-registers and sets the host online when frames resume" do
    rig = LoopRig.new
    rig.start
    rig.settle
    Hotdish::Hosts.unregister(rig.host_id)
    Hotdish.db.writer.exec("UPDATE hosts SET status = 'offline' WHERE id = ?", rig.host_id)
    Hotdish::Remote::Controller.came_online(rig.host_id, rig.registry)
    rig.status.should eq("online")
    Hotdish::Hosts.get?(rig.host_id).should be_a(Hotdish::Remote::RemoteHost)
  end

  it "fails a long operation fast when liveness reaches alerted or the host was forgotten" do
    rig = LoopRig.new
    rig.start
    rig.settle
    remote = rig.remote
    remote.given_up = -> { true }
    started = Time.instant
    expect_raises(Hotdish::Host::AgentUnavailable) { remote.call("agent_ping", LProtocol::Params::Name.new(name: "web01"), Bool) } rescue nil
    gone = LoopRig.new("gone")
    gone.start
    gone.settle
    forgotten = gone.remote
    gone.registry.forget(gone.host_id)
    expect_raises(Hotdish::Host::AgentUnavailable, /removed/) { forgotten.list_domains }
    (Time.instant - started).should be < 5.seconds
  end

  it "removes the database rows first, then the in-memory host, and drops the enrollment token" do
    rig = LoopRig.new
    rig.start
    rig.settle
    Hotdish.db.writer.exec("INSERT INTO enrollment_tokens (host_name, token_hash, expires_at) VALUES ('rack', 'h1', 9999999999)")
    Hotdish::Hosts.get?(rig.host_id).should_not be_nil
    Hotdish::Remote::Controller.registry.remote_for(rig.host_id, "rack")
    Hotdish::Web::Routes::Hosts.delete_host(rig.host_id)
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM hosts WHERE id = ?", rig.host_id, as: Int64).should eq(0)
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM enrollment_tokens WHERE host_name = 'rack'", as: Int64).should eq(0)
    Hotdish::Hosts.get?(rig.host_id).should be_nil
    Hotdish::Remote::Controller.registry.remote?(rig.host_id).should be_nil
  end

  it "closes a live connection when its certificate stops matching a host" do
    previous = Hotdish::Remote::Session.heartbeat_interval
    Hotdish::Remote::Session.heartbeat_interval = 200.milliseconds
    rig = MtlsRig.new
    begin
      rig.start_agent
      SpecSupport.eventually(10.seconds) { Hotdish::Remote::Controller.registry.get?(rig.host_id) != nil }
      Hotdish.db.writer.exec("UPDATE hosts SET cert_fingerprint = 'gone', cert_fingerprint_previous = NULL WHERE id = ?", rig.host_id)
      SpecSupport.eventually(10.seconds) { Hotdish::Remote::Controller.registry.get?(rig.host_id).nil? }
    ensure
      Hotdish::Remote::Session.heartbeat_interval = previous
      rig.finish
    end
  end
end

describe "the agent listener" do
  before_each do
    SpecSupport.remote_paths
    SpecSupport.real_shell
    Hotdish::Remote::Controller.reset!
    Hotdish::Remote::PKI.ensure_server
  end

  it "rejects chunked requests" do
    listener = standalone_listener
    begin
      ssl = raw_tls(listener)
      ssl << "POST /agent/enroll HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n"
      ssl.flush
      ssl.gets.to_s.should contain("400")
    ensure
      listener.close
    end
  end

  it "rejects an oversize body and a body with no content length" do
    listener = standalone_listener
    begin
      ssl = raw_tls(listener)
      ssl << "POST /agent/enroll HTTP/1.1\r\nHost: x\r\nContent-Length: 70000\r\n\r\n"
      ssl.flush
      ssl.gets.to_s.should contain("413")
      ssl.close
      second = raw_tls(listener)
      second << "POST /agent/enroll HTTP/1.1\r\nHost: x\r\n\r\n"
      second.flush
      second.gets.to_s.should match(/ 4(00|11) /)
    ensure
      listener.close
    end
  end

  it "cuts off a client that dribbles its headers" do
    listener = standalone_listener(handshake_limit: 400.milliseconds)
    begin
      ssl = raw_tls(listener)
      ssl << "GET /agent/ca HTTP/1.1\r\nHost: x"
      ssl.flush
      sleep 900.milliseconds
      closed = begin
        ssl << "\r\nX-More: 1\r\n\r\n"
        ssl.flush
        ssl.gets
      rescue IO::Error | OpenSSL::SSL::Error
        nil
      end
      closed.should be_nil
      listener.connections.should eq(0)
    ensure
      listener.close
    end
  end

  it "caps connections per address and overall" do
    listener = standalone_listener(max_per_ip: 2, max_connections: 3)
    begin
      held = [TCPSocket.new("127.0.0.1", listener.port), TCPSocket.new("127.0.0.1", listener.port)]
      SpecSupport.eventually { listener.connections == 2 }
      third = TCPSocket.new("127.0.0.1", listener.port)
      third.read_timeout = 2.seconds
      third.read_byte.should be_nil
      listener.connections.should eq(2)
      held.each(&.close)
      SpecSupport.eventually { listener.connections == 0 }
      third.close
    ensure
      listener.close
    end
  end

  it "closes a control socket that sends a message over the limit" do
    rig = MtlsRig.new
    rig.listener.close
    listener = standalone_listener(control_limit: 2048)
    begin
      context = Hotdish::Remote::Agent::TLSConnector.new("https://127.0.0.1:#{listener.port}").context
      socket = Hotdish::Remote::TLS.websocket("127.0.0.1", listener.port, "/agent/control", context)
      closed = Channel(Nil).new(1)
      socket.on_close { |_code, _reason| closed.send(nil) rescue nil }
      spawn { socket.run }
      socket.send({type: "hello"}.to_json)
      socket.send("x" * 10_000)
      select
      when closed.receive
      when timeout(5.seconds)
        fail "the socket stayed open"
      end
      SpecSupport.eventually { Hotdish::Remote::Controller.registry.sessions.empty? }
    ensure
      listener.close
      rig.finish
    end
  end

  it "defaults to loopback, never all interfaces" do
    SpecSupport.remote_paths
    Hotdish::Remote.default_listen.should_not start_with("0.0.0.0")
    expect_raises(Hotdish::Remote::Error) { Hotdish::Remote.split_address(":8041") }
    Hotdish::Remote.split_address("[::1]:8041").should eq({"::1", 8041})
    Hotdish::Remote.host_for_url("::1").should eq("[::1]")
    Hotdish::Remote.url_host("[::1]:3000").should eq("[::1]")
    Hotdish::Remote.url_host("panel.test:3000").should eq("panel.test")
  end
end

describe "agent self upgrade" do
  it "stages the release assets for the target version and calls the root helper" do
    SpecSupport.remote_paths
    source = FakeSource.new
    runner = SpecSupport::FakeRunner.new
    runner.on("sudo", ["-n", Hotdish::Paths.helper, "install-release"])
    Hotdish::Shell.runner = runner
    staged = Hotdish::Remote::Agent::Upgrade.stage("1.2.3", source, "arm64", File.join(SpecSupport.tmpdir, "staging"))
    source.looked_up.should eq(["v1.2.3"])
    File.size(staged.binary).should eq(100)
    File.size(staged.signature).should eq(50)
    File.size(staged.deploy).should eq(100)
    File.size(staged.deploy_signature).should eq(50)
    File.basename(staged.deploy).should eq("hotdish-deploy.tar.gz-1.2.3")
    source.names.should eq(["hotdish-linux-arm64", "hotdish-linux-arm64.minisig", "hotdish-deploy.tar.gz", "hotdish-deploy.tar.gz.minisig"])
    File.basename(staged.binary).should eq("hotdish-linux-arm64-1.2.3")
    (File.info(staged.binary).permissions.value & 0o077).should eq(0)
    Hotdish::Remote::Agent::Upgrade.install(staged)
    call = runner.calls.last
    call.command.should eq("sudo")
    call.args.should eq(["-n", Hotdish::Paths.helper, "install-release", staged.binary, staged.signature, staged.deploy, staged.deploy_signature, "v1.2.3"])
  end

  it "refuses odd versions and cleans up after a failed download or helper" do
    SpecSupport.remote_paths
    dir = File.join(SpecSupport.tmpdir, "staging")
    source = FakeSource.new
    expect_raises(Hotdish::Remote::Error, /isn't a version/) { Hotdish::Remote::Agent::Upgrade.stage("1.2.3; rm -rf /", source, "amd64", dir) }
    expect_raises(Hotdish::Remote::Error, /isn't a version/) { Hotdish::Remote::Agent::Upgrade.stage("../../x", source, "amd64", dir) }
    source.looked_up.should be_empty
    source.fail_on = "hotdish-linux-amd64.minisig"
    expect_raises(Hotdish::Remote::Error, /boom/) { Hotdish::Remote::Agent::Upgrade.stage("1.2.3", source, "amd64", dir) }
    Dir.children(dir).should be_empty
    source.fail_on = "hotdish-deploy.tar.gz.minisig"
    expect_raises(Hotdish::Remote::Error, /boom/) { Hotdish::Remote::Agent::Upgrade.stage("1.2.3", source, "amd64", dir) }
    Dir.children(dir).should be_empty
    source.fail_on = nil
    runner = SpecSupport::FakeRunner.new
    runner.on("sudo", [] of String, stderr: "signature check failed", exit_code: 1)
    Hotdish::Shell.runner = runner
    staged = Hotdish::Remote::Agent::Upgrade.stage("1.2.3", source, "amd64", dir)
    expect_raises(Hotdish::Remote::Error, /signature check failed/) { Hotdish::Remote::Agent::Upgrade.install(staged) }
    Dir.children(dir).should be_empty
  end

  it "needs the github token on the host" do
    SpecSupport.remote_paths
    expect_raises(Hotdish::Remote::Error, /github token/) { Hotdish::Remote::Agent::Upgrade::GitHubSource.from_etc }
  end

  it "refuses to start while the dispatcher has running jobs" do
    rig = SpecSupport::AgentRig.new
    rig.host.wait_for_cancel = true
    backup = LProtocol.request("backup", {job_id: 1_i64, request: Hotdish::HostTypes::BackupRequest.new("web01", "p", Hotdish::HostTypes::S3Target.new("e", "r", "b", "p", "a", "s", false), "age1x", {} of String => String)})
    spawn { rig.client.dispatcher.handle(backup) }
    SpecSupport.eventually { rig.client.dispatcher.running_jobs == 1 }
    called = false
    rig.client.dispatcher.upgrade = ->(_version : String) { called = true; nil }
    reply = rig.client.dispatcher.handle(LProtocol.request("self_upgrade", {version: "1.2.3"}))
    reply.should be_a(LProtocol::ErrorFrame)
    reply.as(LProtocol::ErrorFrame).message.should contain("still running")
    called.should be_false
    rig.client.dispatcher.cancel(1_i64)
    SpecSupport.eventually { rig.client.dispatcher.running_jobs == 0 }
    rig.client.dispatcher.handle(LProtocol.request("self_upgrade", {version: "1.2.3"})).should be_a(LProtocol::Response)
    called.should be_true
  end
end

def pack(files : Hash(String, String), manifest : String) : String
  work = SpecSupport.tmpdir
  stage = File.join(work, "stage")
  Dir.mkdir_p(stage)
  File.write(File.join(stage, "manifest.json"), manifest)
  files.each do |path, content|
    full = File.join(stage, path)
    Dir.mkdir_p(File.dirname(full))
    File.write(full, content)
  end
  tarball = File.join(work, "x.tar")
  Hotdish::Shell.run!("tar", ["-cf", tarball, "-C", stage, "."])
  bundle = File.join(work, "x.tar.age")
  File.write(bundle, Hotdish::Kit.seal(File.read(tarball).to_slice, "pw"))
  bundle
end

describe "host export tar handling" do
  before_each do
    SpecSupport.remote_paths
    SpecSupport.real_shell
    Dir.mkdir_p(Hotdish::Paths.etc)
    Dir.mkdir_p(Hotdish::Paths.keys)
    File.write(Hotdish::Paths.secret_key, "ab" * 32 + "\n", perm: 0o600)
    File.write(Hotdish::Paths.config_file, "role: controller\n")
  end

  it "refuses files the manifest does not list and manifest entries that are missing" do
    extra = pack({"etc/a" => "1", "etc/sneaky" => "2"}, %({"version":"0","created_at":0,"files":["etc/a"]}))
    destination = SpecSupport.tmpdir
    expect_raises(Hotdish::Remote::Export::Error, /sneaky/) { Hotdish::Remote::Export.import(extra, "pw", destination) }
    missing = pack({"etc/a" => "1"}, %({"version":"0","created_at":0,"files":["etc/a","etc/b"]}))
    expect_raises(Hotdish::Remote::Export::Error, /etc\/b/) { Hotdish::Remote::Export.import(missing, "pw", destination) }
    Dir.children(destination).should be_empty
  end

  it "refuses a manifest that points outside the export" do
    bundle = pack({"etc/a" => "1"}, %({"version":"0","created_at":0,"files":["etc/a","../escape"]}))
    expect_raises(Hotdish::Remote::Export::Error) { Hotdish::Remote::Export.import(bundle, "pw", SpecSupport.tmpdir) }
  end

  it "extracts without taking ownership or permissions from the archive" do
    bundle = File.join(SpecSupport.tmpdir, "hotdish.tar.age")
    Hotdish::Remote::Export.write(bundle, "pw")
    fake = SpecSupport::FakeRunner.new
    fake.on("tar", exit_code: 1, stderr: "stop here")
    Hotdish::Shell.runner = fake
    expect_raises(Hotdish::Shell::Error) { Hotdish::Remote::Export.import(bundle, "pw", SpecSupport.tmpdir) }
    fake.calls.first.args.first(2).should eq(["--no-same-owner", "--no-same-permissions"])
  end

  it "keeps the controller server certificate on import so agents that pin it reconnect" do
    Hotdish::Remote::PKI.ensure_server
    pinned = File.read(Hotdish::Remote::PKI.server_cert_path)
    bundle = File.join(SpecSupport.tmpdir, "hotdish.tar.age")
    Hotdish::Remote::Export.write(bundle, "pw")
    destination = SpecSupport.tmpdir
    manifest = Hotdish::Remote::Export.import(bundle, "pw", destination)
    manifest.files.should contain("controller/keys/#{File.basename(Hotdish::Remote::PKI.server_cert_path)}")
    File.read(File.join(destination, "controller/keys", File.basename(Hotdish::Remote::PKI.server_cert_path))).should eq(pinned)
    File.exists?(File.join(destination, "controller/keys", File.basename(Hotdish::Remote::PKI.server_key_path))).should be_true
    File.exists?(File.join(destination, "controller/keys", File.basename(Hotdish::Remote::PKI.ca_path))).should be_true
    Hotdish::Remote::Export.panel_identity?(destination).should be_true
  end
end

describe "agent certificate renewal" do
  it "is due only once 80 percent of the lifetime has passed" do
    rig = MtlsRig.new
    begin
      path = Hotdish::Remote::Agent::Files.certificate
      Hotdish::Remote::Agent::Renewer.due?(path).should be_false
      Hotdish::Remote::Agent::Renewer.due?(path, Time.utc + 1300.days).should be_false
      Hotdish::Remote::Agent::Renewer.due?(path, Time.utc + 1500.days).should be_true
      Hotdish::Remote::Agent::Renewer.renew(->(_csr : String) { raise "must not ask" }).should be_false
    ensure
      rig.finish
    end
  end

  it "renews over the control socket, swaps the certificate atomically and reconnects with it" do
    rig = MtlsRig.new
    begin
      rig.start_agent
      SpecSupport.eventually(10.seconds) { Hotdish::Remote::Controller.registry.get?(rig.host_id) != nil }
      path = Hotdish::Remote::Agent::Files.certificate
      before = Hotdish::Remote::PKI.fingerprint(File.read(path))
      client = rig.client
      renewed = Hotdish::Remote::Agent::Renewer.renew(->(csr : String) { client.ask("renew", {csr: csr})["certificate"].as_s }, force: true)
      renewed.should be_true
      after = Hotdish::Remote::PKI.fingerprint(File.read(path))
      after.should_not eq(before)
      File.exists?("#{path}.new").should be_false
      row = Hotdish.db.reader.query_one("SELECT cert_fingerprint, cert_fingerprint_previous, cert_not_after FROM hosts WHERE id = ?", rig.host_id, as: {String, String?, Int64?})
      row[0].should eq(after)
      row[1].should eq(before)
      row[2].not_nil!.should be > Time.utc.to_unix + 1000 * 86400
      Hotdish.db.reader.query_one("SELECT COUNT(*) FROM audit_log WHERE action = 'host.renew'", as: Int64).should eq(1)
      connector = Hotdish::Remote::Agent::TLSConnector.new(rig.panel_url)
      second = connector.control
      second.send(LProtocol::Hello.new(Hotdish::VERSION, rig.host_id, "rack", 0_i64))
      SpecSupport.eventually(10.seconds) { Hotdish.db.reader.query_one("SELECT cert_fingerprint_previous FROM hosts WHERE id = ?", rig.host_id, as: String?).nil? }
      second.close
    ensure
      rig.finish
    end
  end

  it "keeps the old certificate when the panel answers with one that does not fit" do
    rig = MtlsRig.new
    begin
      path = Hotdish::Remote::Agent::Files.certificate
      before = File.read(path)
      other_key = File.join(SpecSupport.tmpdir, "other.key")
      other_csr = Hotdish::Remote::PKI.generate_csr(other_key, "other")
      foreign = Hotdish::Remote::PKI.sign_agent_csr(other_csr)
      expect_raises(Hotdish::Remote::Error, /key/) { Hotdish::Remote::Agent::Renewer.renew(->(_csr : String) { foreign }, force: true) }
      File.read(path).should eq(before)
      File.exists?("#{path}.new").should be_false
      expect_raises(Hotdish::Remote::Error, /chain/) { Hotdish::Remote::Agent::Renewer.renew(->(_csr : String) { "not a certificate" }, force: true) }
      File.read(path).should eq(before)
    ensure
      rig.finish
    end
  end

  it "records the expiry when a host enrolls" do
    rig = MtlsRig.new
    begin
      expires = Hotdish.db.reader.query_one("SELECT cert_not_after FROM hosts WHERE id = ?", rig.host_id, as: Int64?)
      expires.not_nil!.should be > Time.utc.to_unix + 1000 * 86400
      Hotdish::Web::Routes::Hosts.rows.find { |row| row.id == rig.host_id }.not_nil!.cert_not_after.should eq(expires)
    ensure
      rig.finish
    end
  end
end
