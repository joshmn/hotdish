require "./remote_helper"
require "../../src/hotdish/remote/installer"
require "kemal"
require "../../src/hotdish/web/helpers"
require "../../src/hotdish/web/routes/hosts"

def installer_fields(**values) : Hash(String, String | Array(String))
  fields = {"address" => "203.0.113.9", "username" => "root", "password" => "hunter2-secret"} of String => (String | Array(String))
  values.each { |key, value| fields[key.to_s] = value }
  fields
end

def sample_key : String
  "-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZW\n-----END OPENSSH PRIVATE KEY-----"
end

def installer_context : HTTP::Server::Context
  request = HTTP::Request.new("POST", "/hosts/install", HTTP::Headers{"Host" => "panel.tailnet.ts.net"})
  response = HTTP::Server::Response.new(IO::Memory.new)
  context = HTTP::Server::Context.new(request, response)
  context.current_user = Hotdish::Web::CurrentUser.new(1_i64, "josh", nil, "csrf-token", true)
  context
end

PROBE_OUTPUT = <<-OUT
  os_id=ubuntu
  os_version=24.04
  arch=x86_64
  hostname=Rack-One
  uid=1000
  kvm=yes
  sudo=yes
  bridge=virbr0
  bridge=br0
  bridge=docker0
  tailscale_ip=100.64.0.7
  OUT

describe Hotdish::Remote::Installer::Request do
  it "accepts a password login with defaults" do
    request = Hotdish::Remote::Installer::Request.from_fields(installer_fields)
    request.port.should eq(22)
    request.password?.should be_true
    request.name.should be_nil
    request.bridge.should be_nil
  end

  it "accepts a key and normalizes line endings" do
    fields = installer_fields(private_key: sample_key.gsub("\n", "\r\n"))
    fields.delete("password")
    request = Hotdish::Remote::Installer::Request.from_fields(fields)
    request.password?.should be_false
    request.private_key.not_nil!.should end_with("-----END OPENSSH PRIVATE KEY-----\n")
    request.private_key.not_nil!.should_not contain("\r")
  end

  it "rejects bad input in plain words" do
    check = ->(fields : Hash(String, String | Array(String))) do
      expect_raises(Hotdish::Remote::Installer::ValidationError) { Hotdish::Remote::Installer::Request.from_fields(fields) }.message.not_nil!
    end
    check.call(installer_fields(address: "")).should contain("IP address")
    check.call(installer_fields(address: "-oProxyCommand=evil")).should contain("doesn't look like")
    check.call(installer_fields(address: "a b")).should contain("doesn't look like")
    check.call(installer_fields(port: "0")).should contain("port")
    check.call(installer_fields(port: "ssh")).should contain("port")
    check.call(installer_fields(username: "")).should contain("username")
    check.call(installer_fields(username: "-evil")).should contain("username")
    check.call(installer_fields(username: "a;b")).should contain("username")
    check.call(installer_fields(password: "")).should contain("password")
    check.call(installer_fields(private_key: sample_key)).should contain("not both")
    check.call(installer_fields(name: "bad name")).should contain("host names")
    check.call(installer_fields(bridge: "br 0")).should contain("bridge")
    check.call(installer_fields(password: "a\nb")).should contain("line breaks")
    bad_key = installer_fields(private_key: "hello")
    bad_key.delete("password")
    check.call(bad_key).should contain("private key")
    encrypted = installer_fields(private_key: "-----BEGIN RSA PRIVATE KEY-----\nProc-Type: 4,ENCRYPTED\nabc\n-----END RSA PRIVATE KEY-----")
    encrypted.delete("password")
    check.call(encrypted).should contain("passphrase")
  end

  it "keeps secrets out of the job params" do
    request = Hotdish::Remote::Installer::Request.from_fields(installer_fields(name: "rack", bridge: "br0"))
    params = request.to_params
    params.values.join(" ").should_not contain("hunter2")
    params["auth"].should eq("password")
  end
end

describe Hotdish::Remote::Installer::Ssh do
  it "builds password commands with sshpass -e and no password in argv" do
    request = Hotdish::Remote::Installer::Request.from_fields(installer_fields(port: "2222"))
    Hotdish::Remote::Installer::Ssh.open(request) do |ssh|
      command, args = ssh.ssh_command("uptime")
      command.should eq("sshpass")
      args[0, 3].should eq(["-e", "ssh", "-F"])
      args.join(" ").should_not contain("hunter2")
      args.should contain("StrictHostKeyChecking=accept-new")
      args.should contain("UserKnownHostsFile=#{ssh.known_hosts}")
      args.should contain("2222")
      args.last(2).should eq(["root@203.0.113.9", "uptime"])
      ssh.env.should eq({"SSHPASS" => "hunter2-secret"})
      copy_command, copy_args = ssh.scp_command(["/a"], "/tmp/x", true)
      copy_command.should eq("sshpass")
      copy_args.join(" ").should_not contain("hunter2")
      copy_args.should contain("-P")
      copy_args.last.should eq("root@203.0.113.9:/tmp/x")
    end
  end

  it "brackets ipv6 addresses for scp" do
    request = Hotdish::Remote::Installer::Request.from_fields(installer_fields(address: "[fd00::5]"))
    Hotdish::Remote::Installer::Ssh.open(request) do |ssh|
      ssh.scp_target("/tmp/x").should eq("root@[fd00::5]:/tmp/x")
    end
  end

  it "writes a 0600 key file for key logins and removes everything afterwards" do
    fields = installer_fields(private_key: sample_key)
    fields.delete("password")
    request = Hotdish::Remote::Installer::Request.from_fields(fields)
    seen_dir = ""
    key_path = ""
    Hotdish::Remote::Installer::Ssh.open(request) do |ssh|
      seen_dir = ssh.dir
      key_path = ssh.key_path.not_nil!
      File.info(key_path).permissions.value.should eq(0o600)
      File.info(ssh.dir).permissions.value.should eq(0o700)
      command, args = ssh.ssh_command("true")
      command.should eq("ssh")
      args.should contain("-i")
      args.should contain(key_path)
      args.join(" ").should_not contain("PRIVATE KEY")
      ssh.env.should be_nil
    end
    File.exists?(key_path).should be_false
    Dir.exists?(seen_dir).should be_false
  end

  it "removes the temp directory when the block raises" do
    request = Hotdish::Remote::Installer::Request.from_fields(installer_fields)
    seen_dir = ""
    expect_raises(Exception, "boom") do
      Hotdish::Remote::Installer::Ssh.open(request) do |ssh|
        seen_dir = ssh.dir
        raise "boom"
      end
    end
    Dir.exists?(seen_dir).should be_false
  end

  it "runs through the shell runner without the password in args or input" do
    runner = SpecSupport::FakeRunner.new
    Hotdish::Shell.runner = runner
    runner.on("sshpass", ["-e", "ssh"], stdout: "ok")
    request = Hotdish::Remote::Installer::Request.from_fields(installer_fields)
    Hotdish::Remote::Installer::Ssh.open(request) { |ssh| ssh.exec!("true") }
    call = runner.calls.first
    call.command.should eq("sshpass")
    call.args.join(" ").should_not contain("hunter2")
    call.input.should be_nil
  end

  it "explains ssh failures in plain words" do
    request = Hotdish::Remote::Installer::Request.from_fields(installer_fields)
    explain = ->(stderr : String, code : Int32) { Hotdish::Remote::Installer::Ssh.explain(stderr, request, code) }
    explain.call("root@x: Permission denied (publickey,password).", 255).should contain("refused that username and password")
    explain.call("ssh: connect to host x port 22: Connection refused", 255).should contain("nothing is answering SSH")
    explain.call("ssh: Could not resolve hostname x", 255).should contain("couldn't find a host")
    explain.call("Connection timed out during banner exchange", 255).should contain("couldn't reach")
  end
end

describe Hotdish::Remote::Installer::Probe do
  it "parses a realistic probe" do
    probe = Hotdish::Remote::Installer::Probe.parse(PROBE_OUTPUT)
    probe.ubuntu_ok?.should be_true
    probe.normalized_arch.should eq("amd64")
    probe.kvm.should be_true
    probe.usable_bridges.should eq(["br0"])
    probe.tailscale_ip.should eq("100.64.0.7")
    probe.suggested_name.should eq("rack-one")
    request = Hotdish::Remote::Installer::Request.from_fields(installer_fields)
    probe.problems(request, "amd64").should be_empty
    probe.chosen_bridge(request).should eq("br0")
  end

  it "reports every problem in plain words" do
    output = "os_id=debian\nos_version=12\narch=aarch64\nhostname=x\nuid=1000\nkvm=no\nsudo=no\ntailscale_ip=\n"
    probe = Hotdish::Remote::Installer::Probe.parse(output)
    request = Hotdish::Remote::Installer::Request.from_fields(installer_fields(username: "bob", bridge: "br9"))
    problems = probe.problems(request, "amd64")
    problems.join("\n").should contain("Ubuntu 24.04")
    problems.join("\n").should contain("/dev/kvm")
    problems.join("\n").should contain("bob can't run sudo")
    problems.join("\n").should contain("this server is arm64 but this panel is amd64")
    problems.join("\n").should contain("no network bridge yet. create one (br0) and try again")
    probe.tailscale_ip.should be_nil
  end

  it "refuses a bridge the server doesn't have" do
    probe = Hotdish::Remote::Installer::Probe.parse(PROBE_OUTPUT)
    request = Hotdish::Remote::Installer::Request.from_fields(installer_fields(bridge: "br9"))
    probe.problems(request, "amd64").join.should contain("no bridge called br9. it has: br0")
  end

  it "rejects old ubuntu" do
    Hotdish::Remote::Installer::Probe.parse("os_id=ubuntu\nos_version=22.04\n").ubuntu_ok?.should be_false
    Hotdish::Remote::Installer::Probe.parse("os_id=ubuntu\nos_version=26.04\n").ubuntu_ok?.should be_true
  end
end

describe Hotdish::Remote::Installer do
  it "builds the install command with secrets only in the env file" do
    stage = "/tmp/hotdish-install.aB3dE9"
    command = Hotdish::Remote::Installer.install_command(stage, "ubuntu", "https://tower.tail80c2f1.ts.net:8041", "br0")
    command.should start_with("sudo -n bash -c 'set -a;")
    command.should contain("--role agent")
    command.should contain("--no-harden")
    command.should contain("--panel https://tower.tail80c2f1.ts.net:8041")
    command.should contain("--bridge br0")
    command.should contain("--binary #{stage}/hotdish")
    command.should contain("--deploy-dir #{stage}/deploy")
    command.should_not contain("TOKEN")
    command.should_not contain("TS_AUTHKEY")
    Hotdish::Remote::Installer.install_command(stage, "root", "https://p:8041", "br0").should start_with("bash -c")
  end

  it "quotes values in the env file" do
    text = Hotdish::Remote::Installer.env_file(["A=1", "B=it's"])
    text.should contain("A=1\n")
    text.should contain("B=")
    text.should_not contain("B=it's\n")
  end

  it "picks the panel url from settings" do
    Hotdish::Remote::Installer.panel_url("https://fallback:8041").should eq("https://fallback:8041")
    Hotdish::Settings.set("agent.tls_names", "tower.tail80c2f1.ts.net, 10.0.0.2")
    Hotdish::Settings.set("agent.listen", "100.64.0.1:8041")
    Hotdish::Remote::Installer.panel_url.should eq("https://tower.tail80c2f1.ts.net:8041")
    Hotdish::Settings.set("agent.public_url", "https://other.example:8041")
    Hotdish::Remote::Installer.panel_url.should eq("https://other.example:8041")
  end

  it "bakes every deploy file and writes them with modes" do
    dir = SpecSupport.tmpdir
    Hotdish::Remote::Installer::Files.write_to(dir)
    Hotdish::Remote::Installer::Files.names.each do |name|
      File.exists?(File.join(dir, name)).should be_true
    end
    File.read(File.join(dir, "install.sh")).should eq(File.read(File.join(__DIR__, "../../deploy/install.sh")))
    File.info(File.join(dir, "install.sh")).permissions.value.should eq(0o755)
  end

  it "fails the job when the arch differs, before sending anything" do
    runner = SpecSupport::FakeRunner.new
    Hotdish::Shell.runner = runner
    runner.on("sshpass", ["-e", "ssh"], stdout: "os_id=ubuntu\nos_version=24.04\narch=riscv64\nhostname=x\nkvm=yes\nsudo=root\nbridge=br0\ntailscale_ip=100.1.1.1\n")
    runner.on("ssh-keygen", [] of String, stdout: "256 SHA256:abc 203.0.113.9 (ED25519)")
    request = Hotdish::Remote::Installer::Request.from_fields(installer_fields)
    reporter = Hotdish::Jobs::MemoryReporter.new
    installer = Hotdish::Remote::Installer.new(request, Hotdish::Audit::Actor.system, "https://p:8041", reporter)
    error = expect_raises(Hotdish::Remote::Installer::Failure) { installer.run }
    error.message.not_nil!.should contain("this server is riscv64")
    runner.ran?("sshpass", "-e", "scp").should be_false
    runner.calls.each { |call| call.args.join(" ").should_not contain("hunter2") }
    reporter.lines.join("\n").should contain("SHA256:abc")
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM audit_log WHERE action = 'host.install'", as: Int64).should eq(1)
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM audit_log WHERE details LIKE '%hunter2%'", as: Int64).should eq(0)
  end
end

describe "add server route" do
  it "renders the form with the copy and no secrets echoed" do
    html = Hotdish::Web::Routes::Hosts.new_server(installer_context)
    html.should contain("Hotdish connects to your server over SSH once")
    html.should contain("never saved")
    html.should contain("Install it yourself instead")
  end

  it "re-renders with the error and without the password on a bad form" do
    context = installer_context
    context.request.body = "address=203.0.113.9&username=root&password=hunter2-secret&private_key=x&_csrf=csrf-token"
    context.request.headers["Content-Type"] = "application/x-www-form-urlencoded"
    html = Hotdish::Web::Routes::Hosts.install_server(context).to_s
    context.response.status_code.should eq(422)
    html.should contain("not both")
    html.should_not contain("hunter2")
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM jobs WHERE kind = 'host.install'", as: Int64).should eq(0)
  end

  it "lists the add server button on the hosts page" do
    html = Hotdish::Web::Routes::Hosts.page(installer_context)
    html.should contain("/hosts/new")
    html.should contain("Install it yourself instead")
  end
end
