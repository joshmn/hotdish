require "./rigs"
require "amber"
require "../../src/hotdish/remote/join"
require "../../src/hotdish/remote/installer/local_bridge"
require "../../src/hotdish/web/helpers"
require "../../src/hotdish/web/controllers/hosts_controller"
require "../../src/hotdish/web/controllers/join_controller"

module JoinSpec
  def self.setup(public : Bool = false) : String
    SpecSupport.remote_paths
    SpecSupport.real_shell
    Hotdish::Remote::Join::Endpoints.reset
    Hotdish::Remote::Join::Artifacts.reset
    binary = File.join(SpecSupport.tmpdir, "hotdish")
    File.write(binary, "pretend binary #{Random::Secure.hex(4)}")
    Hotdish::Remote::Join::Artifacts.binary_override = binary
    Hotdish::Remote::Join::Artifacts.release_fetcher = ->(_tag : String, _name : String) { raise "github is down" }
    Hotdish::Settings.set("agent.connect", "public") if public
    binary
  end

  def self.create(name : String? = nil, tailscale : Bool = true, bridge : Bool = true, web : String? = nil, now : Time = Time.utc) : Hotdish::Remote::Join::Created
    Hotdish::Remote::Join.create(name, tailscale, bridge, "https://panel.tailnet.ts.net:8041", web, Hotdish::Audit::Actor.new("josh"), now)
  end

  def self.handle(method : String, path : String, body : String? = nil, ip : String = "198.51.100.7", query : String? = nil) : Hotdish::Remote::Join::Endpoints::Reply
    Hotdish::Remote::Join::Endpoints.handle(method, path, query, body, ip)
  end

  def self.start(token : String, ip : String = "198.51.100.7", arch : String = Hotdish::Remote::Join::Artifacts.panel_arch, hostname : String = "Rack-Two") : Hotdish::Remote::Join::Endpoints::Reply
    handle("POST", "/join/#{token}/start", URI::Params.encode({"hostname" => hostname, "arch" => arch, "tailscale" => "1"}), ip)
  end

  def self.context(path : String = "/hosts", headers : HTTP::Headers = HTTP::Headers{"Host" => "panel.tailnet.ts.net"}, method : String = "GET", body : String? = nil) : HTTP::Server::Context
    headers["Content-Type"] = "application/x-www-form-urlencoded" if body
    request = HTTP::Request.new(method, path, headers, body)
    response = HTTP::Server::Response.new(IO::Memory.new)
    context = HTTP::Server::Context.new(request, response)
    context.current_user = Hotdish::Auth::Identity.new(1_i64, "josh", nil, "csrf-token", true)
    context
  end

  def self.tar_names(bytes : Bytes) : Array(String)
    output = IO::Memory.new
    Process.run("tar", ["-tvf", "-"], input: IO::Memory.new(bytes), output: output)
    output.to_s.lines
  end
end

describe Hotdish::Remote::Join do
  it "stores only a hash of the token and keeps it out of the audit log" do
    JoinSpec.setup
    created = JoinSpec.create("rack2")
    created.token.should match(Hotdish::Remote::Join::TOKEN_FORMAT)
    stored = Hotdish.db.reader.query_one("SELECT token_hash FROM host_joins WHERE id = ?", created.row.id, as: String)
    stored.should eq(Hotdish::Remote::Enrollment.hash(Hotdish::Remote::Join.full_token(created.token)))
    stored.should_not contain(created.token)
    Hotdish.db.reader.query_all("SELECT details FROM audit_log", as: String).join.should_not contain(created.token)
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM enrollment_tokens", as: Int64).should eq(0)
    Hotdish::Remote::Join.lookup(created.token).not_nil!.id.should eq(created.row.id)
    Hotdish::Remote::Join.lookup("not a token").should be_nil
  end

  it "prints a plain https command when the panel has a trusted https address and -k otherwise" do
    JoinSpec.setup
    trusted = JoinSpec.create(web: "https://panel.tailnet.ts.net")
    trusted.command.should eq("curl -fsSL https://panel.tailnet.ts.net/join/#{trusted.token} | sudo bash")
    trusted.to_json_hash[:note].should be_nil
    plain = JoinSpec.create
    plain.command.should eq("curl -fsSLk https://panel.tailnet.ts.net:8041/join/#{plain.token} | sudo bash")
    plain.to_json_hash[:note].not_nil!.should contain("Tailscale")
  end

  it "picks the web address only when it is https on a real name" do
    Hotdish::Remote::Join.web_base("panel.example.com", true, false).should eq("https://panel.example.com")
    Hotdish::Remote::Join.web_base("panel.example.com:8443", true, true).should eq("https://panel.example.com:8443")
    Hotdish::Remote::Join.web_base("panel.example.com", false, false).should be_nil
    Hotdish::Remote::Join.web_base("panel.tailnet.ts.net", false, false).should eq("https://panel.tailnet.ts.net")
    Hotdish::Remote::Join.web_base("panel.tailnet.ts.net:8040", false, false).should be_nil
    Hotdish::Remote::Join.web_base("panel.tailnet.ts.net", true, true).should be_nil
    Hotdish::Remote::Join.web_base("203.0.113.5", true, false).should be_nil
    Hotdish::Remote::Join.web_base("localhost:8040", true, false).should be_nil
    Hotdish::Remote::Join.web_base("evil.example.com/x", true, false).should be_nil
    Hotdish::Remote::Join.web_base(nil, true, false).should be_nil
  end

  it "follows the same name and tailscale rules as the SSH form" do
    JoinSpec.setup
    SpecSupport.add_remote_host("taken")
    expect_raises(Hotdish::Remote::Join::Error, /already a host called taken/) { JoinSpec.create("taken") }
    expect_raises(Hotdish::Remote::Join::Error, /letters, numbers/) { JoinSpec.create("bad name!") }
    expect_raises(Hotdish::Remote::Join::Error, /only takes hosts over tailscale/) { JoinSpec.create(tailscale: false) }
    Hotdish::Settings.set("agent.connect", "public")
    JoinSpec.create(tailscale: false).row.tailscale.should be_false
  end

  it "expires after an hour and disappears from the pending list" do
    JoinSpec.setup
    old = JoinSpec.create("old", now: Time.utc - 2.hours)
    fresh = JoinSpec.create("fresh")
    Hotdish::Remote::Join.usable?(old.row).should be_false
    Hotdish::Remote::Join.usable?(fresh.row).should be_true
    Hotdish::Remote::Join.pending.map(&.name).should eq(["fresh"])
    Hotdish::Remote::Join.lookup(old.token).should be_nil
    fresh.row.minutes_left.should eq(60)
  end

  it "is consumed when the server enrolls, after which the downloads stop working" do
    JoinSpec.setup
    created = JoinSpec.create("rack2")
    reply = JoinSpec.start(created.token)
    reply.status.should eq(200)
    reply.body.should contain("name=rack2\n")
    Hotdish.db.reader.query_one("SELECT host_name FROM enrollment_tokens", as: String).should eq("rack2")
    key = File.join(SpecSupport.tmpdir, "agent.key")
    csr = Hotdish::Remote::PKI.generate_csr(key, "rack2")
    result = Hotdish::Remote::Enrollment.redeem(Hotdish::Remote::Join.full_token(created.token), csr)
    result.host_name.should eq("rack2")
    JoinSpec.handle("GET", "/join/#{created.token}").status.should eq(410)
    JoinSpec.handle("GET", "/join/#{created.token}/binary", query: "arch=amd64").status.should eq(410)
    JoinSpec.handle("GET", "/join/#{created.token}/deploy.tar").status.should eq(410)
    JoinSpec.handle("POST", "/join/#{created.token}/tailscale-key", "ask=1").status.should eq(410)
    JoinSpec.handle("GET", "/join/#{created.token}/status").body.should eq("waiting\n")
    expect_raises(Hotdish::Remote::EnrollmentError) { Hotdish::Remote::Enrollment.redeem(Hotdish::Remote::Join.full_token(created.token), csr) }
  end

  it "cancelling removes the join and any enrollment token it made" do
    JoinSpec.setup
    created = JoinSpec.create("rack2")
    JoinSpec.start(created.token).status.should eq(200)
    Hotdish::Remote::Join.cancel(created.row.id, Hotdish::Audit::Actor.new("josh")).not_nil!.name.should eq("rack2")
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM enrollment_tokens", as: Int64).should eq(0)
    JoinSpec.handle("GET", "/join/#{created.token}").status.should eq(404)
  end
end

describe Hotdish::Remote::Join::Endpoints do
  it "serves the script without a login and audits the source address" do
    JoinSpec.setup
    created = JoinSpec.create("rack2")
    reply = JoinSpec.handle("GET", "/join/#{created.token}", ip: "203.0.113.44")
    reply.status.should eq(200)
    reply.content_type.should contain("shellscript")
    reply.body.should start_with("#!/usr/bin/env bash\n")
    reply.body.should contain("HD_TOKEN=#{created.token}")
    ip = Hotdish.db.reader.query_one("SELECT source_ip FROM audit_log WHERE action = 'host.join_script'", as: String?)
    ip.should eq("203.0.113.44")
  end

  it "refuses unknown tokens and records the attempt" do
    JoinSpec.setup
    reply = JoinSpec.handle("GET", "/join/#{"a" * 32}", ip: "203.0.113.9")
    reply.status.should eq(404)
    reply.body.should contain("Make a new one")
    Hotdish.db.reader.query_one("SELECT result FROM audit_log WHERE action = 'host.join_refused'", as: String).should eq("failed")
  end

  it "rate limits each address" do
    JoinSpec.setup
    Hotdish::Remote::Join::Endpoints.burst = 3.0
    Hotdish::Remote::Join::Endpoints.rate = 0.001
    begin
      3.times { JoinSpec.handle("GET", "/join/#{"b" * 32}", ip: "203.0.113.10").status.should eq(404) }
      JoinSpec.handle("GET", "/join/#{"b" * 32}", ip: "203.0.113.10").status.should eq(429)
      JoinSpec.handle("GET", "/join/#{"b" * 32}", ip: "203.0.113.11").status.should eq(404)
    ensure
      Hotdish::Remote::Join::Endpoints.burst = 30.0
      Hotdish::Remote::Join::Endpoints.rate = 0.5
      Hotdish::Remote::Join::Endpoints.reset
    end
  end

  it "hands out the binary and install files only after the start, and checks out against the script" do
    binary = JoinSpec.setup
    created = JoinSpec.create("rack2")
    JoinSpec.handle("GET", "/join/#{created.token}/binary", query: "arch=amd64").status.should eq(409)
    JoinSpec.handle("GET", "/join/#{created.token}/deploy.tar").status.should eq(409)
    arch = Hotdish::Remote::Join::Artifacts.panel_arch
    start = JoinSpec.start(created.token, arch: arch)
    sha = Digest::SHA256.new.file(binary).final.hexstring
    start.body.should contain("sha256=#{sha}")
    script = JoinSpec.handle("GET", "/join/#{created.token}").body
    script.should contain("HD_BINARY_SHA=#{sha}")
    reply = JoinSpec.handle("GET", "/join/#{created.token}/binary", query: "arch=#{arch}")
    reply.status.should eq(200)
    reply.file.should eq(binary)
    deploy = JoinSpec.handle("GET", "/join/#{created.token}/deploy.tar")
    deploy.status.should eq(200)
    bytes = deploy.bytes.not_nil!
    script.should contain("HD_DEPLOY_SHA=#{Digest::SHA256.hexdigest(bytes)}")
    listing = JoinSpec.tar_names(bytes)
    listing.size.should eq(Hotdish::Remote::Installer::Files.names.size)
    listing.all?(&.starts_with?("-")).should be_true
    listing.join.should contain("install.sh")
  end

  it "only lets one server use a command, but lets the same server run it again" do
    JoinSpec.setup
    created = JoinSpec.create
    first = JoinSpec.start(created.token, hostname: "Rack-Two")
    first.body.should contain("name=rack-two\n")
    JoinSpec.start(created.token, hostname: "Rack-Two").status.should eq(200)
    other = JoinSpec.start(created.token, ip: "198.51.100.99")
    other.status.should eq(409)
    other.body.should contain("already running on another host")
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM jobs WHERE kind = 'host.join'", as: Int64).should eq(1)
  end

  it "says plainly when a server name is taken" do
    JoinSpec.setup
    SpecSupport.add_remote_host("rack-two")
    created = JoinSpec.create
    reply = JoinSpec.start(created.token, hostname: "rack-two")
    reply.status.should eq(409)
    reply.body.should contain("there's already a host called rack-two")
  end

  it "points a server of the other architecture at the manual route when the panel can't fetch the build" do
    JoinSpec.setup
    created = JoinSpec.create("rack2")
    other = Hotdish::Remote::Join::Artifacts.panel_arch == "amd64" ? "aarch64" : "x86_64"
    reply = JoinSpec.start(created.token, arch: other)
    reply.status.should eq(409)
    reply.body.should contain("this panel is #{Hotdish::Remote::Join::Artifacts.panel_arch}")
    reply.body.should contain("github is down")
    reply.body.should contain("The manual route")
    JoinSpec.start(created.token, arch: "riscv64").body.should contain("amd64 and arm64")
  end

  it "refuses another architecture's build when its signature doesn't check out" do
    JoinSpec.setup
    dir = SpecSupport.tmpdir
    Hotdish::Remote::Join::Artifacts.release_fetcher = ->(_tag : String, name : String) do
      path = File.join(dir, name)
      File.write(path, "fake #{name}")
      path
    end
    other = Hotdish::Remote::Join::Artifacts.panel_arch == "amd64" ? "arm64" : "amd64"
    expect_raises(Hotdish::Remote::Join::Artifacts::Unavailable) { Hotdish::Remote::Join::Artifacts.binary_path(other) }
    Hotdish::Remote::Join::Artifacts.minisign_key.should match(/\ARW/)
  end

  it "says minisign is missing when it can't be run, and still refuses the build" do
    JoinSpec.setup
    runner = SpecSupport::FakeRunner.new
    runner.on("minisign", exit_code: 127, stderr: "No such file or directory")
    Hotdish::Shell.runner = runner
    begin
      error = expect_raises(Hotdish::Remote::Join::Artifacts::Unavailable) { Hotdish::Remote::Join::Artifacts.verify("/tmp/build", "/tmp/build.minisig", "hotdish 1.0.0 amd64") }
      error.message.to_s.should contain("minisign isn't installed")
      error.message.to_s.should_not contain("doesn't check out")
      runner.on("minisign", exit_code: 1, stderr: "Signature verification failed")
      error = expect_raises(Hotdish::Remote::Join::Artifacts::Unavailable) { Hotdish::Remote::Join::Artifacts.verify("/tmp/build", "/tmp/build.minisig", "hotdish 1.0.0 amd64") }
      error.message.to_s.should contain("doesn't check out")
    ensure
      SpecSupport.real_shell
    end
  end

  it "records progress steps only from a fixed list" do
    JoinSpec.setup
    created = JoinSpec.create("rack2")
    JoinSpec.handle("POST", "/join/#{created.token}/progress", "step=installing").status.should eq(410)
    JoinSpec.start(created.token)
    JoinSpec.handle("POST", "/join/#{created.token}/progress", "step=installing").status.should eq(200)
    Hotdish::Remote::Join.find(created.row.id).not_nil!.step_text.not_nil!.should contain("running the installer")
    JoinSpec.handle("POST", "/join/#{created.token}/progress", "step=rm+-rf").status.should eq(409)
  end

  it "won't hand out a tailscale key for a command made without tailscale" do
    JoinSpec.setup(public: true)
    created = JoinSpec.create("rack2", tailscale: false)
    JoinSpec.start(created.token)
    JoinSpec.handle("POST", "/join/#{created.token}/tailscale-key", "ask=1").status.should eq(409)
  end
end

describe Hotdish::Remote::Join::Script do
  it "puts only quoted, checked values and no secrets other than the token into the script" do
    JoinSpec.setup
    created = JoinSpec.create("rack2", bridge: false)
    settings = Hotdish::Remote::Join::Script.settings(created.row, created.token)
    script = Hotdish::Remote::Join::Script.render(settings)
    script.should contain("HD_INSECURE=1")
    script.should contain("HD_CREATE_BRIDGE=0")
    script.should contain("HD_AGENT_URL=https://panel.tailnet.ts.net:8041")
    script.should_not contain("@@SETTINGS@@")
    script.should_not match(/tskey-[A-Za-z0-9]{4}/)
    script.should_not contain("eval")
    script.should_not match(/^\s*#(?!!)/m)
    script.should contain("HOTDISH_ENROLL_TOKEN=\"$HD_ENROLL_TOKEN\" TS_AUTHKEY=\"$ts_key\"")
    script.should_not contain("--enroll-token")
    bad = Hotdish::Remote::Join::Script::Settings.new("https://x.example.com'; rm -rf /", created.token, true, "https://panel.tailnet.ts.net:8041", "amd64", "0" * 64, "0" * 64, true, true, [] of String)
    expect_raises(Hotdish::Remote::Join::Error) { Hotdish::Remote::Join::Script.render(bad) }
    flagged = Hotdish::Remote::Join::Script::Settings.new("https://x.example.com", created.token, false, "https://panel.tailnet.ts.net:8041", "amd64", "0" * 64, "0" * 64, true, true, ["--no-auto-updates", "$(reboot)"])
    flagged_script = Hotdish::Remote::Join::Script.render(flagged)
    flagged_script.should contain("HD_FLAGS=(--no-auto-updates)")
    flagged_script.should contain("HD_INSECURE=0")
  end

  it "counts a step as sent only once the panel takes it, and retries before giving up" do
    JoinSpec.setup
    created = JoinSpec.create("rack2")
    script = Hotdish::Remote::Join::Script.render(Hotdish::Remote::Join::Script.settings(created.row, created.token))
    script.should contain("report bridge_done 12")
    script.should contain("report failed 6")
    body = script.sub(/^main "\$@"\s*\z/m, "")
    body.should_not contain("main \"$@\"")
    harness = body + <<-SH
      WORK=$(mktemp -d)
      LOG=/dev/null
      sleep() { :; }
      calls=0
      panel() { calls=$((calls + 1)); [ "$calls" -gt 4 ]; }
      report bridge_done 12
      echo "first sent=$STEP_SENT calls=$calls"
      calls=0
      report bridge_done 12
      echo "again calls=$calls"
      panel() { calls=$((calls + 1)); return 1; }
      report installing
      echo "lost sent=$STEP_SENT calls=$calls"
      rm -rf "$WORK"
      SH
    path = File.join(SpecSupport.tmpdir, "report.sh")
    File.write(path, harness)
    output = IO::Memory.new
    status = Process.run("bash", [path], output: output, error: output)
    fail(output.to_s) unless status.success?
    text = output.to_s
    text.should contain("first sent=bridge_done calls=5")
    text.should contain("again calls=0")
    text.should contain("lost sent=bridge_done calls=3")
    text.should contain("couldn't tell the panel about this step (installing)")
  end

  it "is valid bash, passes shellcheck when it's installed, and refuses to run without root" do
    JoinSpec.setup
    created = JoinSpec.create("rack2")
    script = Hotdish::Remote::Join::Script.render(Hotdish::Remote::Join::Script.settings(created.row, created.token))
    path = File.join(SpecSupport.tmpdir, "join.sh")
    File.write(path, script)
    Process.run("bash", ["-n", path]).success?.should be_true
    if Process.find_executable("shellcheck")
      output = IO::Memory.new
      status = Process.run("shellcheck", ["-s", "bash", path], output: output, error: output)
      fail(output.to_s) unless status.success?
    end
    unless LibC.getuid == 0
      error = IO::Memory.new
      status = Process.run("bash", [path], error: error, output: Process::Redirect::Close)
      status.success?.should be_false
      error.to_s.should contain("run this as root")
    end
  end
end

describe Hotdish::Remote::Join::Tarball do
  it "writes a tar that tar reads back with the right modes" do
    bytes = Hotdish::Remote::Join::Tarball.build([
      Hotdish::Remote::Join::Tarball::Entry.new("install.sh", 0o755, "#!/bin/sh\necho hi\n"),
      Hotdish::Remote::Join::Tarball::Entry.new("config.yml", 0o644, "a: 1\n"),
    ])
    (bytes.size % 512).should eq(0)
    listing = JoinSpec.tar_names(bytes)
    listing[0].should start_with("-rwxr-xr-x")
    listing[0].should contain("install.sh")
    listing[1].should start_with("-rw-r--r--")
  end
end

describe Hotdish::Remote::Join::Watcher do
  it "turns the join into the host when it connects, then runs the usual lockdown step" do
    rig = MtlsRig.new
    begin
      Hotdish::Settings.set("hardening.auto", "false")
      Hotdish::Remote::Join.poll_interval = 50.milliseconds
      created = JoinSpec.create
      Hotdish.db.writer.exec("UPDATE host_joins SET status = 'running', name = 'rack', source_ip = '203.0.113.20' WHERE id = ?", created.row.id)
      job_id = Hotdish::Remote::Join::Watcher.start(created.row.id, "rack", Hotdish::Audit::Actor.new("josh"))
      rig.start_agent
      SpecSupport.eventually(10.seconds) { Hotdish.db.reader.query_one("SELECT status FROM jobs WHERE id = ?", job_id, as: String) == "succeeded" }
      Hotdish::Remote::Join.find(created.row.id).not_nil!.status.should eq("connected")
      Hotdish::Remote::Join.pending.should be_empty
      Hotdish::Remote::Join.status(Hotdish::Remote::Join.find(created.row.id).not_nil!).should eq("connected")
      Hotdish.db.reader.query_one("SELECT address FROM hosts WHERE id = ?", rig.host_id, as: String?).should eq("203.0.113.20")
      log = Hotdish::Jobs.find(job_id).not_nil!.log
      log.should contain("rack is connected")
      log.should contain("automatic hardening is off")
    ensure
      Hotdish::Remote::Join.poll_interval = 2.seconds
      rig.finish
    end
  end

  it "says so when the host goes quiet, with bridge advice while it's moving its network" do
    JoinSpec.setup
    Hotdish::Remote::Join.poll_interval = 20.milliseconds
    Hotdish::Remote::Join.quiet_after = 100.milliseconds
    begin
      created = JoinSpec.create("quiet", now: Time.utc - 59.minutes - 58.seconds)
      Hotdish.db.writer.exec("UPDATE host_joins SET status = 'running', step = 'bridge' WHERE id = ?", created.row.id)
      job_id = Hotdish::Remote::Join::Watcher.start(created.row.id, "quiet", Hotdish::Audit::Actor.new("josh"))
      SpecSupport.eventually(5.seconds) { Hotdish.db.reader.query_one("SELECT status FROM jobs WHERE id = ?", job_id, as: String) == "failed" }
      log = Hotdish::Jobs.find(job_id).not_nil!.log
      log.should contain("no word from the host")
      log.should contain("puts its old network back by itself within 3 minutes")
    ensure
      Hotdish::Remote::Join.poll_interval = 2.seconds
      Hotdish::Remote::Join.quiet_after = 5.minutes
    end
  end

  it "words the quiet note for the other steps" do
    Hotdish::Remote::Join.quiet_text("installing", 5.minutes).should eq("no word from the host for 5 minutes. The command may still be working, or it may have stopped or lost its connection to the panel. /var/log/hotdish-join.log on the host says which")
    Hotdish::Remote::Join.quiet_text(nil, 30.seconds).should start_with("no word from the host for a minute.")
  end

  it "fails the join when the command expires before the server enrolls" do
    JoinSpec.setup
    Hotdish::Remote::Join.poll_interval = 20.milliseconds
    begin
      created = JoinSpec.create("late", now: Time.utc - 59.minutes - 59.seconds)
      Hotdish.db.writer.exec("UPDATE host_joins SET status = 'running' WHERE id = ?", created.row.id)
      job_id = Hotdish::Remote::Join::Watcher.start(created.row.id, "late", Hotdish::Audit::Actor.new("josh"))
      SpecSupport.eventually(5.seconds) { Hotdish.db.reader.query_one("SELECT status FROM jobs WHERE id = ?", job_id, as: String) == "failed" }
      row = Hotdish::Remote::Join.find(created.row.id).not_nil!
      row.failed?.should be_true
      row.error.not_nil!.should contain("expired")
    ensure
      Hotdish::Remote::Join.poll_interval = 2.seconds
    end
  end
end

describe "join command on the panel" do
  it "shows the paste a command tab with the address it will use" do
    JoinSpec.setup
    html = Hotdish::Web::Controllers::HostEnrollmentController.new(JoinSpec.context("/hosts/new?via=command")).new_server
    html.should contain("Paste a command on the host")
    html.should contain(%(action="/hosts/join"))
    html.should contain("https://panel.tailnet.ts.net:8041")
    html.should_not contain(%(action="/hosts/install"))
  end

  it "makes a command and shows it once with a copy button and the -k note" do
    JoinSpec.setup
    context = JoinSpec.context("/hosts/join", HTTP::Headers{"Host" => "panel.tailnet.ts.net:8040"}, "POST", "name=rack2&create_bridge=1&tailscale=yes")
    html = Hotdish::Web::Controllers::HostEnrollmentController.new(context).create_join
    row = Hotdish::Remote::Join.pending.first
    row.name.should eq("rack2")
    row.create_bridge.should be_true
    html.should match(/curl -fsSLk https:\/\/panel\.tailnet\.ts\.net:8041\/join\/[A-Za-z0-9_-]{32} \| sudo bash/)
    html.should contain(%(data-copy="#join_command"))
    html.should contain("works once and expires in an hour")
    html.should contain("fine over Tailscale")
  end

  it "waits on the command page for the host and loads the script that moves to the log" do
    JoinSpec.setup
    context = JoinSpec.context("/hosts/join", HTTP::Headers{"Host" => "panel.tailnet.ts.net:8040"}, "POST", "name=rack2&tailscale=yes")
    html = Hotdish::Web::Controllers::HostEnrollmentController.new(context).create_join
    row = Hotdish::Remote::Join.pending.first
    html.should contain(%(data-join-watch="#{row.id}"))
    html.should contain("Waiting for the host to run the command")
    html.should contain("It expires in 60 minutes.")
    html.should contain(%(data-join-state="running" hidden))
    context.page.scripts.should eq("js/system.js js/join.js")
    form = Hotdish::Web::Controllers::HostEnrollmentController.new(JoinSpec.context("/hosts/new?via=command")).new_server
    form.should_not contain("data-join-watch")
  end

  it "reports the join's state as it goes from waiting to running with a job" do
    JoinSpec.setup
    created = JoinSpec.create("rack2")
    Hotdish::Remote::Join.view(created.row).status.should eq("waiting")
    Hotdish::Remote::Join.view(created.row, Time.utc.to_unix + 2.hours.total_seconds.to_i64).status.should eq("expired")
    Hotdish::Remote::Join.view(nil).status.should eq("gone")
    hub = Hotdish::Events.hub
    subscription = hub.subscribe
    hub.listen(subscription, "join:#{created.row.id}")
    begin
      JoinSpec.start(created.token).status.should eq(200)
      message = JSON.parse(subscription.channel.receive)
      message["topic"].as_s.should eq("join:#{created.row.id}")
      message["data"]["status"].as_s.should eq("running")
      job_id = message["data"]["job_id"].as_i64
      job_id.should eq(Hotdish::Remote::Join.find(created.row.id).not_nil!.job_id)
      context = JoinSpec.context("/hosts/joins/#{created.row.id}")
      context.request.matched_route.params["id"] = created.row.id.to_s
      state = JSON.parse(Hotdish::Web::Controllers::HostEnrollmentController.new(context).join_state)
      state["status"].as_s.should eq("running")
      state["job_id"].as_i64.should eq(job_id)
      context.response.headers["Content-Type"].should eq("application/json")
      Hotdish::Remote::Join.cancel(created.row.id, Hotdish::Audit::Actor.new("josh"))
      gone = JSON.parse(subscription.channel.receive)
      gone["data"]["status"].as_s.should eq("gone")
    ensure
      hub.unsubscribe(subscription)
    end
  end

  it "routes the state lookup to the join, not to a host tab" do
    router = Amber::Server.router
    Hotdish::Web::Controllers::HostEnrollmentController.routes unless router.match("GET", "/hosts/joins/1").found?
    found = router.match("GET", "/hosts/joins/5")
    found.found?.should be_true
    found.payload.not_nil!.resource.should eq("/hosts/joins/:id")
    found.params["id"].should eq("5")
  end

  it "uses the https web address without -k when the panel is behind https" do
    JoinSpec.setup
    headers = HTTP::Headers{"Host" => "panel.example.com", "X-Forwarded-Proto" => "https"}
    request = HTTP::Request.new("POST", "/hosts/join", headers.merge!({"Content-Type" => "application/x-www-form-urlencoded"}), "name=rack2")
    request.remote_address = Socket::IPAddress.new("127.0.0.1", 40000)
    context = HTTP::Server::Context.new(request, HTTP::Server::Response.new(IO::Memory.new))
    context.current_user = Hotdish::Auth::Identity.new(1_i64, "josh", nil, "csrf-token", true)
    html = Hotdish::Web::Controllers::HostEnrollmentController.new(context).create_join
    html.should match(/curl -fsSL https:\/\/panel\.example\.com\/join\/[A-Za-z0-9_-]{32} \| sudo bash/)
    html.should_not contain("fine over Tailscale")
  end

  it "shows a pending join on the Hosts page until it expires" do
    JoinSpec.setup
    waiting = JoinSpec.create("rack2")
    running = JoinSpec.create("rack3")
    Hotdish.db.writer.exec("UPDATE host_joins SET status = 'running', step = 'installing', source_ip = '203.0.113.30' WHERE id = ?", running.row.id)
    JoinSpec.create("gone", now: Time.utc - 2.hours)
    html = Hotdish::Web::Controllers::HostsController.new(JoinSpec.context).index
    html.should contain("rack2")
    html.should contain("Waiting for you to run the command")
    html.should contain("Expires in 60 minutes")
    html.should contain("rack3")
    html.should contain("203.0.113.30")
    html.should contain("The host is running the installer")
    html.should contain("/hosts/joins/#{waiting.row.id}/cancel")
    html.should_not contain("gone")
  end

  it "makes a command from the API" do
    JoinSpec.setup
    context = JoinSpec.context("/api/v1/hosts/join", method: "POST", body: "name=rack9&tailscale=false&bridge=true")
    Hotdish::Settings.set("agent.connect", "public")
    json = JSON.parse(Hotdish::Web::Api.call(context) { Hotdish::Web::Controllers::HostEnrollmentController.new(context).make_join("rack9", false, true).to_json_hash.to_json })
    json["command"].as_s.should contain("/join/")
    json["tailscale"].as_bool.should be_false
    json["bridge"].as_bool.should be_true
    json["single_use"].as_bool.should be_true
  end
end

describe "join endpoints on the agent port" do
  it "serves the script over TLS to a client with no certificate" do
    rig = MtlsRig.new
    begin
      binary = File.join(SpecSupport.tmpdir, "hotdish")
      File.write(binary, "pretend binary")
      Hotdish::Remote::Join::Artifacts.binary_override = binary
      Hotdish::Remote::Join::Endpoints.reset
      created = JoinSpec.create("shelf")
      client = Hotdish::Remote::TLS.http("127.0.0.1", rig.listener.port, Hotdish::Remote::TLS.unverified_client)
      response = client.get("/join/#{created.token}")
      response.status_code.should eq(200)
      response.body.should contain("HD_TOKEN=#{created.token}")
      response.headers["Cache-Control"].should eq("no-store")
      client.close
      other = Hotdish::Remote::TLS.http("127.0.0.1", rig.listener.port, Hotdish::Remote::TLS.unverified_client)
      other.get("/join/#{"c" * 32}").status_code.should eq(404)
      other.close
    ensure
      rig.finish
    end
  end
end

describe Hotdish::Remote::Installer::LocalBridge do
  it "uses a bridge the server already has and ignores docker and libvirt ones" do
    dir = SpecSupport.tmpdir
    ["virbr0", "docker0", "br1", "eth0"].each { |name| Dir.mkdir_p(File.join(dir, name)) }
    ["virbr0", "docker0", "br1"].each { |name| Dir.mkdir_p(File.join(dir, name, "bridge")) }
    bridge = Hotdish::Remote::Installer::LocalBridge.new(IO::Memory.new)
    bridge.net_dir = dir
    bridge.existing.should eq(["br1"])
    bridge.run.should eq("br1")
  end

  it "moves the network onto br0 with the same files and undo timer as the SSH form" do
    runner = SpecSupport::FakeRunner.new
    Hotdish::Shell.runner = runner
    runner.on("sh", [] of String, stdout: Hotdish::Remote::Installer::Network::SCHEDULED_MARKER)
    runner.on("ip", ["-j", "route", "show", "default"], stdout: network_fixture("default_route.json"))
    runner.on("sh", ["-c", Hotdish::Remote::Installer::Network::ReadScript.build("eth0")], stdout: network_fixture("static_onlink.txt"))
    runner.on("sh", ["-c", Hotdish::Remote::Installer::Network::VerifyScript.build("eth0")], stdout: network_fixture("verify_ok.txt"))
    runner.on("sh", ["-c", Hotdish::Remote::Installer::Network::StopRollbackScript.build])
    output = IO::Memory.new
    bridge = Hotdish::Remote::Installer::LocalBridge.new(output)
    bridge.net_dir = SpecSupport.tmpdir
    bridge.stage_root = SpecSupport.tmpdir
    bridge.settle = 0.seconds
    bridge.run.should eq("br0")
    applied = runner.calls.find { |call| call.command == "sh" && call.args.first?.try(&.ends_with?("apply.sh")) }.not_nil!
    File.exists?(applied.args.first).should be_false
    runner.ran?("sh", "-c", Hotdish::Remote::Installer::Network::StopRollbackScript.build).should be_true
    output.to_s.should contain("goes back by itself in 180 seconds")
  end

  it "says the change undoes itself when the bridge doesn't come up" do
    runner = SpecSupport::FakeRunner.new
    Hotdish::Shell.runner = runner
    runner.on("sh", [] of String, stdout: Hotdish::Remote::Installer::Network::SCHEDULED_MARKER)
    runner.on("ip", ["-j", "route", "show", "default"], stdout: network_fixture("default_route.json"))
    runner.on("sh", ["-c", Hotdish::Remote::Installer::Network::ReadScript.build("eth0")], stdout: network_fixture("static_onlink.txt"))
    runner.on("sh", ["-c", Hotdish::Remote::Installer::Network::VerifyScript.build("eth0")], stdout: network_fixture("verify_early.txt"))
    bridge = Hotdish::Remote::Installer::LocalBridge.new(IO::Memory.new)
    bridge.net_dir = SpecSupport.tmpdir
    bridge.stage_root = SpecSupport.tmpdir
    bridge.settle = 0.seconds
    bridge.interval = 10.milliseconds
    bridge.limit = 30.milliseconds
    expect_raises(Hotdish::Remote::Installer::Failure, /comes back by itself within 3 minutes/) { bridge.run }
    runner.ran?("sh", "-c", Hotdish::Remote::Installer::Network::StopRollbackScript.build).should be_false
  end

  it "keeps the undo armed when the bridge has the address and route but the card never joined it" do
    runner = SpecSupport::FakeRunner.new
    Hotdish::Shell.runner = runner
    runner.on("sh", [] of String, stdout: Hotdish::Remote::Installer::Network::SCHEDULED_MARKER)
    runner.on("ip", ["-j", "route", "show", "default"], stdout: network_fixture("default_route.json"))
    runner.on("sh", ["-c", Hotdish::Remote::Installer::Network::ReadScript.build("eth0")], stdout: network_fixture("static_onlink.txt"))
    runner.on("sh", ["-c", Hotdish::Remote::Installer::Network::VerifyScript.build("eth0")], stdout: network_fixture("verify_empty_bridge.txt"))
    bridge = Hotdish::Remote::Installer::LocalBridge.new(IO::Memory.new)
    bridge.net_dir = SpecSupport.tmpdir
    bridge.stage_root = SpecSupport.tmpdir
    bridge.settle = 0.seconds
    bridge.interval = 10.milliseconds
    bridge.limit = 30.milliseconds
    expect_raises(Hotdish::Remote::Installer::Failure, /eth0 isn't part of br0/) { bridge.run }
    runner.ran?("sh", "-c", Hotdish::Remote::Installer::Network::StopRollbackScript.build).should be_false
  end

  it "refuses to move a card that VMs use through macvtap, without scheduling anything" do
    runner = SpecSupport::FakeRunner.new
    Hotdish::Shell.runner = runner
    runner.on("ip", ["-j", "route", "show", "default"], stdout: network_fixture("default_route.json"))
    runner.on("sh", ["-c", Hotdish::Remote::Installer::Network::ReadScript.build("eth0")], stdout: network_fixture("static_macvtap.txt"))
    bridge = Hotdish::Remote::Installer::LocalBridge.new(IO::Memory.new)
    bridge.net_dir = SpecSupport.tmpdir
    bridge.stage_root = SpecSupport.tmpdir
    expect_raises(Hotdish::Remote::Installer::Failure, /eth0 is in use/) { bridge.run }
    runner.calls.none? { |call| call.command == "sh" && call.args.first?.try(&.ends_with?("apply.sh")) }.should be_true
  end
end

describe "join routes on the web port" do
  it "answers without a session and reads the client address" do
    JoinSpec.setup
    created = JoinSpec.create("rack2")
    request = HTTP::Request.new("GET", "/join/#{created.token}", HTTP::Headers{"Host" => "panel.example.com"})
    request.remote_address = Socket::IPAddress.new("203.0.113.61", 50000)
    io = IO::Memory.new
    response = HTTP::Server::Response.new(io)
    context = HTTP::Server::Context.new(request, response)
    Hotdish::Web::Controllers::JoinController.new(context).serve
    response.close
    io.to_s.should contain("HD_TOKEN=#{created.token}")
    Hotdish::Web::AuthHandler.public_path?("/join/#{created.token}").should be_true
    Hotdish.db.reader.query_one("SELECT source_ip FROM audit_log WHERE action = 'host.join_script'", as: String?).should eq("203.0.113.61")
  end
end

def network_fixture(name : String) : String
  File.read(File.join(__DIR__, "../fixtures/remote/network", name))
end
