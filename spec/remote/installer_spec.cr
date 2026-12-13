require "./remote_helper"
require "../../src/hotdish/remote/installer"
require "amber"
require "../../src/hotdish/web/helpers"
require "../../src/hotdish/web/controllers/hosts_controller"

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
  context.current_user = Hotdish::Auth::Identity.new(1_i64, "josh", nil, "csrf-token", true)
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
    problems.join("\n").should contain("This host is arm64 but this panel is amd64")
    problems.join("\n").should contain("has no network bridge yet. Tick Create a network bridge")
    probe.tailscale_ip.should be_nil
  end

  it "refuses a bridge the server doesn't have" do
    probe = Hotdish::Remote::Installer::Probe.parse(PROBE_OUTPUT)
    request = Hotdish::Remote::Installer::Request.from_fields(installer_fields(bridge: "br9"))
    probe.problems(request, "amd64").join.should contain("no bridge called br9. It has: br0")
  end

  it "rejects old ubuntu" do
    Hotdish::Remote::Installer::Probe.parse("os_id=ubuntu\nos_version=22.04\n").ubuntu_ok?.should be_false
    Hotdish::Remote::Installer::Probe.parse("os_id=ubuntu\nos_version=26.04\n").ubuntu_ok?.should be_true
  end
end

describe Hotdish::Remote::Installer do
  it "builds the install command with secrets only in the env file" do
    stage = "/tmp/hotdish-install.aB3dE9"
    command = Hotdish::Remote::Installer.install_command(stage, "ubuntu", "https://panel.example.ts.net:8041", "br0")
    command.should start_with("sudo -n bash -c 'set -a;")
    command.should contain("--role agent")
    command.should contain("--no-harden")
    command.should contain("--panel https://panel.example.ts.net:8041")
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
    Hotdish::Settings.set("agent.tls_names", "panel.example.ts.net, 10.0.0.2")
    Hotdish::Settings.set("agent.listen", "100.64.0.1:8041")
    Hotdish::Remote::Installer.panel_url.should eq("https://panel.example.ts.net:8041")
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
    error.message.not_nil!.should contain("This host is riscv64")
    runner.ran?("sshpass", "-e", "scp").should be_false
    runner.calls.each { |call| call.args.join(" ").should_not contain("hunter2") }
    reporter.lines.join("\n").should contain("SHA256:abc")
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM audit_log WHERE action = 'host.install'", as: Int64).should eq(1)
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM audit_log WHERE details LIKE '%hunter2%'", as: Int64).should eq(0)
  end
end

describe "the installer's temporary sudo" do
  it "says so when it couldn't be removed" do
    runner = SpecSupport::FakeRunner.new
    Hotdish::Shell.runner = runner
    runner.on("sshpass", ["-e", "ssh"], stdout: "os_id=ubuntu\nos_version=24.04\narch=amd64\nhostname=x\nkvm=yes\nsudo=yes\nbridge=br0\ntailscale_ip=\n")
    request = Hotdish::Remote::Installer::Request.from_fields(installer_fields(username: "bob"))
    {1 => "sudo rm -f /etc/sudoers.d/hotdish-install-temporary", 0 => "removed the temporary sudo access"}.each do |exit_code, words|
      reporter = Hotdish::Jobs::MemoryReporter.new
      installer = Hotdish::Remote::Installer.new(request, Hotdish::Audit::Actor.system, "https://p:8041", reporter)
      Hotdish::Remote::Installer::Ssh.open(request) do |ssh|
        runner.on("sshpass", ["-e", "ssh"], stdout: "os_id=ubuntu\nos_version=24.04\narch=amd64\nhostname=x\nkvm=yes\nsudo=yes\nbridge=br0\ntailscale_ip=\n")
        installer.borrow_sudo(ssh, "pw")
        runner.on("sshpass", ["-e", "ssh"], stderr: "sudo: no", exit_code: exit_code)
        installer.clean_remote(ssh)
      end
      log = reporter.lines.join("\n")
      log.should contain(words)
      log.should_not contain("removed the temporary sudo access") if exit_code == 1
    end
  end
end

describe "add server route" do
  it "renders the form with the copy and no secrets echoed" do
    html = Hotdish::Web::Controllers::HostEnrollmentController.new(installer_context).new_server
    html.should contain("Hot Dish logs in over SSH once")
    html.should contain("then deleted")
    html.should contain("Install it yourself instead")
  end

  it "re-renders with the error and without the password on a bad form" do
    context = installer_context
    context.request.body = "address=203.0.113.9&username=root&password=hunter2-secret&private_key=x&_csrf=csrf-token"
    context.request.headers["Content-Type"] = "application/x-www-form-urlencoded"
    html = Hotdish::Web::Controllers::HostEnrollmentController.new(context).install_server.to_s
    context.response.status_code.should eq(422)
    html.should contain("not both")
    html.should_not contain("hunter2")
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM jobs WHERE kind = 'host.install'", as: Int64).should eq(0)
  end

  it "lists the add server button on the hosts page" do
    html = Hotdish::Web::Controllers::HostsController.new(installer_context).index
    html.should contain("/hosts/new")
    html.should contain("Install it yourself instead")
  end
end

private alias Network = Hotdish::Remote::Installer::Network

def network_fixture(name : String) : String
  File.read(File.join(__DIR__, "../fixtures/remote/network", name))
end

class SequenceRunner < SpecSupport::FakeRunner
  alias Handler = Proc(String, String?, {String, Int32}?)

  property handler : Handler? = nil

  def run(command : String, args : Array(String), input : String?, env : Hash(String, String)?) : Hotdish::Shell::Result
    if (script = handler) && command == "sshpass"
      if reply = script.call(args.last, input)
        @calls << Call.new(command, args, input)
        return Hotdish::Shell::Result.new(command, args, reply[0], reply[1] == 0 ? "" : "ssh: connect to host x port 22: Connection refused", reply[1], 0.seconds)
      end
    end
    super
  end
end

describe Hotdish::Remote::Installer::Network do
  it "picks the card with the best default route" do
    Network.default_nic(network_fixture("default_route.json")).should eq("eth0")
    Network.default_nic(network_fixture("default_route_two.json")).should eq("ens3")
    expect_raises(Hotdish::Remote::Installer::Failure, /no default network route/) { Network.default_nic("[]") }
  end

  it "refuses odd card names" do
    expect_raises(Hotdish::Remote::Installer::Failure) { Network::ReadScript.command("eth0; reboot") }
  end

  it "reads a static address with a gateway outside its prefix" do
    state = Network.read("eth0", network_fixture("static_onlink.txt"))
    state.dhcp4.should be_false
    state.mac.should eq("52:54:00:ab:cd:ef")
    state.addresses.should eq(["104.218.100.19/32"])
    state.routes.map { |route| {route.to, route.via, route.on_link} }.should eq([{"0.0.0.0/0", "104.218.100.1", true}])
    state.nameservers.should eq(["1.1.1.1", "8.8.8.8"])
    state.search.should be_empty
    state.files.should eq(["50-cloud-init.yaml"])
  end

  it "generates the static on-link netplan file" do
    state = Network.read("eth0", network_fixture("static_onlink.txt"))
    Network::Netplan.build(state).should eq(<<-YAML + "\n")
      network:
        version: 2
        renderer: networkd
        ethernets:
          eth0:
            dhcp4: false
            dhcp6: false
            accept-ra: false
        bridges:
          br0:
            interfaces: [eth0]
            macaddress: "52:54:00:ab:cd:ef"
            dhcp4: false
            dhcp6: false
            addresses:
              - "104.218.100.19/32"
            routes:
              - to: "0.0.0.0/0"
                via: "104.218.100.1"
                on-link: true
            nameservers:
              addresses: [1.1.1.1, 8.8.8.8]
            parameters:
              stp: false
              forward-delay: 0
      YAML
  end

  it "generates a normal static file with v6, extra routes and search domains" do
    state = Network.read("ens3", network_fixture("static_normal.txt"))
    state.files.should eq(["00-installer-config.yaml"])
    state.routes.map(&.on_link).should eq([false, false, false])
    yaml = Network::Netplan.build(state)
    YAML.parse(yaml)["network"]["bridges"]["br0"]["addresses"].as_a.map(&.as_s).should eq(["192.0.2.10/24", "2001:db8:1::10/64"])
    yaml.should contain("        - to: \"0.0.0.0/0\"\n          via: \"192.0.2.1\"\n        - to: \"172.16.0.0/16\"")
    yaml.should contain("        - to: \"::/0\"\n          via: \"2001:db8:1::1\"\n          metric: 1024")
    yaml.should contain("addresses: [192.0.2.53, 192.0.2.54]")
    yaml.should contain("search: [example.net]")
    yaml.should_not contain("on-link")
    yaml.should contain("macaddress: \"52:54:00:12:34:56\"")
  end

  it "generates the dhcp file and leaves other cards' files alone" do
    state = Network.read("eth0", network_fixture("dhcp.txt"))
    state.dhcp4.should be_true
    state.original_ip.should eq("198.51.100.23")
    Network::Netplan.build(state).should eq(<<-YAML + "\n")
      network:
        version: 2
        renderer: networkd
        ethernets:
          eth0:
            dhcp4: false
            dhcp6: false
            accept-ra: false
        bridges:
          br0:
            interfaces: [eth0]
            macaddress: "bc:24:11:aa:bb:cc"
            dhcp4: true
            dhcp6: false
            parameters:
              stp: false
              forward-delay: 0
      YAML
    static = Network.read("ens3", network_fixture("static_normal.txt"))
    static.files.should_not contain("90-extra.yaml")
  end

  it "keeps the fixed addresses and routes a dhcp host also has" do
    fixture = network_fixture("dhcp.txt")
      .sub(%({"family":"inet6","local":"fe80), %({"family":"inet6","local":"2001:db8:9::2","prefixlen":64,"scope":"global"},{"family":"inet6","local":"fe80))
      .sub("@@route6\n[]", %(@@route6\n[{"dst":"default","gateway":"fe80::1","dev":"eth0","protocol":"static","metric":1024,"flags":["onlink"]}]))
    state = Network.read("eth0", fixture)
    state.dhcp4.should be_true
    state.addresses.should eq(["2001:db8:9::2/64"])
    bridge = YAML.parse(Network::Netplan.build(state))["network"]["bridges"]["br0"]
    bridge["dhcp4"].as_bool.should be_true
    bridge["addresses"].as_a.map(&.as_s).should eq(["2001:db8:9::2/64"])
    bridge["routes"].as_a.map { |route| {route["to"].as_s, route["via"].as_s} }.should eq([{"::/0", "fe80::1"}])
    lost = %(@@addr\n[{"addr_info":[{"local":"198.51.100.23"}]}]\n@@route4\n[{"dst":"default","dev":"br0"}]\n)
    Network.verify(state, lost).should eq("br0 doesn't have the address 2001:db8:9::2")
  end

  it "doesn't pin a dhcp address that never expires" do
    fixture = network_fixture("dhcp.txt").sub(%("dynamic":true,), "")
    Network.read("eth0", fixture).addresses.should be_empty
  end

  it "keeps dhcp6 on for a host with a fixed IPv4 address" do
    fixture = network_fixture("static_normal.txt").sub("    ens3:\n", "    ens3:\n      dhcp6: true\n")
    bridge = YAML.parse(Network::Netplan.build(Network.read("ens3", fixture)))["network"]["bridges"]["br0"]
    bridge["dhcp4"].as_bool.should be_false
    bridge["dhcp6"].as_bool.should be_true
  end

  it "refuses files it can't split or networks it doesn't understand" do
    shared = network_fixture("static_normal.txt").sub("    ens3:", "    ens9:\n      dhcp4: true\n    ens3:")
    expect_raises(Hotdish::Remote::Installer::Failure, /other network cards too/) { Network.read("ens3", shared) }
    bridged = network_fixture("static_normal.txt").sub("@@file /etc/netplan/90-extra.yaml\nnetwork:\n  version: 2\n  ethernets:\n    ens9:\n      dhcp4: true\n", "@@file /etc/netplan/90-extra.yaml\nnetwork:\n  version: 2\n  bridges:\n    br5:\n      interfaces: [ens3]\n")
    expect_raises(Hotdish::Remote::Installer::Failure, /already part of br5/) { Network.read("ens3", bridged) }
    nothing = network_fixture("dhcp.txt").sub(/@@file .*\z/m, "")
    expect_raises(Hotdish::Remote::Installer::Failure, /couldn't find a netplan file/) { Network.read("eth0", nothing) }
    vlan = network_fixture("dhcp.txt").sub("\"link_type\":\"ether\"", "\"link_type\":\"ether\",\"linkinfo\":{\"info_kind\":\"bond\"}")
    expect_raises(Hotdish::Remote::Installer::Failure, /bond device/) { Network.read("eth0", vlan) }
  end

  it "decides on-link from the prefix" do
    Network.in_subnet?("192.0.2.1", "192.0.2.10/24").should be_true
    Network.in_subnet?("192.0.3.1", "192.0.2.10/24").should be_false
    Network.in_subnet?("104.218.100.1", "104.218.100.19/32").should be_false
    Network.in_subnet?("10.0.0.1", "10.0.1.5/23").should be_true
    Network.in_subnet?("2001:db8:1::1", "2001:db8:1::10/64").should be_true
    Network.in_subnet?("2001:db8:2::1", "2001:db8:1::10/64").should be_false
    Network.in_subnet?("192.0.2.1", "2001:db8::1/64").should be_false
  end

  it "writes a rollback script that puts everything back" do
    state = Network.read("eth0", network_fixture("static_onlink.txt"))
    script = Network::RollbackScript.build(state, 1_764_600_000_i64)
    script.should start_with("#!/bin/sh\nexport PATH=")
    script.should contain("B=/etc/netplan/hotdish-backup-1764600000\n")
    script.should contain("[ -e \"$B/50-cloud-init.yaml\" ] && mv -f \"$B/50-cloud-init.yaml\" \"/etc/netplan/50-cloud-init.yaml\"")
    script.should contain("rm -f /etc/netplan/60-hotdish-bridge.yaml")
    script.should contain("cp -a \"$B/cloud-init-disable.bak\" /etc/cloud/cloud.cfg.d/99-disable-network-config.cfg")
    script.should contain("rm -f /etc/cloud/cloud.cfg.d/99-disable-network-config.cfg")
    script.should contain("[ \"${HOTDISH_NO_APPLY:-0}\" = 1 ] && exit 0")
    script.index("HOTDISH_NO_APPLY").not_nil!.should be < script.index("netplan apply").not_nil!
    script.should contain("ip link del br0")
    script.should end_with("netplan apply\nexit 0\n")
  end

  it "writes an apply script that validates and arms the undo before applying" do
    state = Network.read("eth0", network_fixture("static_onlink.txt"))
    script = Network::ApplyScript.build(state, 1_764_600_000_i64, "/tmp/hotdish-install.aB3dE9")
    script.should contain("must mv \"/etc/netplan/50-cloud-init.yaml\" \"$B/50-cloud-init.yaml\"")
    script.should contain("must install -m 0600 \"$STAGE/bridge.yaml\" /etc/netplan/60-hotdish-bridge.yaml")
    script.should contain("must netplan generate")
    generate = script.index("must netplan generate").not_nil!
    arm = script.index("--unit=hotdish-bridge-rollback --on-active=180 /bin/sh /root/hotdish-bridge-rollback.sh").not_nil!
    apply = script.index("--unit=hotdish-bridge-apply --on-active=5").not_nil!
    generate.should be < arm
    arm.should be < apply
    script.should contain("install -m 0700 \"$STAGE/rollback.sh\" /root/hotdish-bridge-rollback.sh")
    script.should contain("hotdish-bridge-scheduled")
  end

  it "generates scripts that parse as shell" do
    state = Network.read("eth0", network_fixture("static_onlink.txt"))
    [Network::RollbackScript.build(state, 1_i64), Network::ApplyScript.build(state, 1_i64, "/tmp/hotdish-install.aB3dE9")].each do |script|
      output = IO::Memory.new
      status = Process.run("sh", ["-n"], input: IO::Memory.new(script), output: output, error: output)
      status.success?.should be_true
    end
  end

  it "checks the bridge after the move" do
    state = Network.read("eth0", network_fixture("static_onlink.txt"))
    Network.verify(state, network_fixture("verify_ok.txt")).should be_nil
    Network.verify(state, network_fixture("verify_early.txt")).should eq("br0 doesn't have the address 104.218.100.19")
  end

  it "fails the check when the card never joined the bridge, even though the bridge has the address and route" do
    state = Network.read("eth0", network_fixture("static_onlink.txt"))
    Network.verify(state, network_fixture("verify_empty_bridge.txt")).should eq("eth0 isn't part of br0")
    Network.verify(state, network_fixture("verify_no_carrier.txt")).should eq("br0 has no link")
  end

  it "accepts a gateway that drops ping but answers arp, and fails one that answers neither" do
    state = Network.read("eth0", network_fixture("static_onlink.txt"))
    Network.verify(state, network_fixture("verify_ping_blocked.txt")).should be_nil
    Network.verify(state, network_fixture("verify_gateway_silent.txt")).should eq("the gateway 104.218.100.1 doesn't answer on br0")
  end

  it "checks the card's membership, the bridge's link and the gateway in the verify script" do
    script = Network::VerifyScript.build("eth0")
    script.should contain("ip -j link show dev eth0")
    script.should contain("ip -j link show dev br0")
    script.should contain("ping -c1 -W2 -I br0")
    script.should contain("ip -j neigh show")
    expect_raises(Hotdish::Remote::Installer::Failure) { Network::VerifyScript.build("eth0; reboot") }
    output = IO::Memory.new
    Process.run("sh", ["-n"], input: IO::Memory.new(script), output: output, error: output).success?.should be_true
  end

  it "refuses a card that macvtap interfaces or direct VMs are using, before changing anything" do
    error = expect_raises(Hotdish::Remote::Installer::Failure) { Network.read("eth0", network_fixture("static_macvtap.txt")) }
    message = error.message.not_nil!
    message.should contain("macvtap5 (macvtap), macvtap8 (macvtap) sit on it")
    message.should contain("the VMs stox, sentry are set up to use it directly")
    message.should contain("Nothing was changed")
    message.should_not contain("virbr0")
    expect_raises(Hotdish::Remote::Installer::Failure, /the VM stox is set up to use it directly/) { Network.read("eth0", network_fixture("static_direct_vm.txt")) }
    expect_raises(Hotdish::Remote::Installer::Failure, /eth0 is already part of br5/) { Network.read("eth0", network_fixture("static_enslaved.txt")) }
  end

  it "asks the host about stacked links and direct VMs before the netplan files" do
    script = Network::ReadScript.build("eth0")
    script.should contain("ip -j -d link show")
    script.should contain("virsh -c qemu:///system list --all --name")
    script.index!("@@links").should be < script.index!("@@netplan")
    script.index!("@@direct").should be < script.index!("@@netplan")
    output = IO::Memory.new
    Process.run("sh", ["-n"], input: IO::Memory.new(script), output: output, error: output).success?.should be_true
  end
end

def bridge_job(runner : SequenceRunner, verify_replies : Array({String, Int32}), username : String = "root") : {Hotdish::Remote::Installer, Hotdish::Jobs::MemoryReporter}
  fields = installer_fields(username: username, create_bridge: "1")
  request = Hotdish::Remote::Installer::Request.from_fields(fields)
  reporter = Hotdish::Jobs::MemoryReporter.new
  installer = Hotdish::Remote::Installer.new(request, Hotdish::Audit::Actor.system, "https://p:8041", reporter)
  installer.stage_dir = "/tmp/hotdish-install.aB3dE9"
  installer.reconnect_settle = 0.seconds
  installer.reconnect_interval = 2.milliseconds
  installer.reconnect_limit = 60.milliseconds
  queue = verify_replies.dup
  runner.handler = ->(remote : String, input : String?) do
    if remote == Hotdish::Remote::Installer::Network::ROUTE_COMMAND
      {network_fixture("default_route.json"), 0}
    elsif remote.includes?("@@netplan")
      {network_fixture("static_onlink.txt"), 0}
    elsif remote.includes?("apply.sh")
      {"hotdish-bridge-scheduled\n", 0}
    elsif remote.includes?("ip -j addr show dev br0")
      queue.size > 1 ? queue.shift : (queue.first? || {"", 255})
    elsif remote.includes?("systemctl stop hotdish-bridge-rollback.timer")
      {"", 0}
    elsif remote.includes?("cat > ")
      {"", 0}
    end
  end
  {installer, reporter}
end

describe "bridge creation job" do
  it "moves the network, reconnects, and cancels the undo" do
    runner = SequenceRunner.new
    Hotdish::Shell.runner = runner
    installer, reporter = bridge_job(runner, [{"", 255}, {network_fixture("verify_early.txt"), 0}, {network_fixture("verify_ok.txt"), 0}])
    state = Hotdish::Remote::Installer::Ssh.open(installer.request) { |ssh| installer.create_bridge(ssh) }
    state.nic.should eq("eth0")
    remotes = runner.calls.select { |call| call.command == "sshpass" }.map(&.args.last)
    remotes.index! { |remote| remote.includes?("sh /tmp/hotdish-install.aB3dE9/apply.sh") }.should be < remotes.index! { |remote| remote.includes?("systemctl stop") }
    remotes.count { |remote| remote.includes?("ip -j addr show dev br0") }.should eq(3)
    remotes.last.should contain("systemctl stop hotdish-bridge-rollback.timer 2>/dev/null; systemctl stop hotdish-bridge-rollback.service 2>/dev/null")
    written = runner.calls.select(&.input).map(&.input.not_nil!)
    written.any?(&.includes?("macaddress: \"52:54:00:ab:cd:ef\"")).should be_true
    written.any?(&.includes?("netplan apply")).should be_true
    runner.calls.each { |call| call.args.join(" ").should_not contain("hunter2") }
    log = reporter.lines.join("\n")
    log.should contain("the network card carrying the host's internet connection is eth0")
    log.should contain("cancelling the automatic undo")
    log.should contain("the host is reachable again (try 3)")
  end

  it "fails with the undo message when the host never comes back and leaves the timer alone" do
    runner = SequenceRunner.new
    Hotdish::Shell.runner = runner
    installer, _ = bridge_job(runner, [{"", 255}])
    error = expect_raises(Hotdish::Remote::Installer::Failure) do
      Hotdish::Remote::Installer::Ssh.open(installer.request) { |ssh| installer.create_bridge(ssh) }
    end
    error.message.should eq("the host didn't come back after its network moved onto a bridge. The change undoes itself within 3 minutes. Wait for that, then try again or use your provider's console")
    runner.calls.none? { |call| call.args.last.includes?("systemctl stop") }.should be_true
  end

  it "wraps privileged commands in sudo for non-root users" do
    Hotdish::Remote::Installer.as_root("ubuntu", ["sh", "/tmp/x/apply.sh"]).should eq("sudo -n sh /tmp/x/apply.sh")
    Hotdish::Remote::Installer.as_root("root", ["sh", "/tmp/x/apply.sh"]).should eq("sh /tmp/x/apply.sh")
  end

  it "fails before changing anything when the apply script can't prepare" do
    runner = SequenceRunner.new
    Hotdish::Shell.runner = runner
    installer, _ = bridge_job(runner, [{"", 255}])
    previous = runner.handler.not_nil!
    runner.handler = ->(remote : String, input : String?) do
      remote.includes?("sh /tmp/hotdish-install.aB3dE9/apply.sh") ? {"", 1} : previous.call(remote, input)
    end
    error = expect_raises(Hotdish::Remote::Installer::Failure, /nothing was changed/) do
      Hotdish::Remote::Installer::Ssh.open(installer.request) { |ssh| installer.create_bridge(ssh) }
    end
    runner.calls.none? { |call| call.args.last.includes?("ip -j addr show dev br0") }.should be_true
  end
end

describe "bridge option" do
  it "reads the checkbox and keeps it out of nothing secret" do
    on = Hotdish::Remote::Installer::Request.from_fields(installer_fields(create_bridge: "1"))
    on.create_bridge.should be_true
    Hotdish::Remote::Installer::Request.from_fields(installer_fields).create_bridge.should be_false
    on.to_params["create_bridge"].should eq("true")
  end

  it "needs no bridge problem when creating one" do
    probe = Hotdish::Remote::Installer::Probe.parse(PROBE_OUTPUT.sub("bridge=br0\n", ""))
    on = Hotdish::Remote::Installer::Request.from_fields(installer_fields(create_bridge: "1"))
    probe.problems(on, "amd64").should be_empty
    probe.chosen_bridge(on).should eq("br0")
    named = Hotdish::Remote::Installer::Request.from_fields(installer_fields(create_bridge: "1", bridge: "vmbr0"))
    probe.problems(named, "amd64").join.should contain("Leave the bridge blank")
  end

  it "shows the checkbox ticked on the form" do
    html = Hotdish::Web::Controllers::HostEnrollmentController.new(installer_context).new_server
    html.should contain("Create a network bridge if the host doesn't have one")
    html.should match(/name="create_bridge" type="checkbox" value="1" checked/)
  end
end

describe Hotdish::Remote::Installer::Pending do
  it "keeps a failed install with its secret so it can be retried, and forgets it once removed" do
    request = Hotdish::Remote::Installer::Request.new("203.0.113.7", 22, "root", "hunter22pass", nil, "pv1", nil, true)
    id = Hotdish::Remote::Installer::Pending.save(request)
    Hotdish.db.reader.query_one("SELECT secret FROM host_installs WHERE id = ?", id, as: String).should_not contain("hunter22pass")
    Hotdish::Remote::Installer::Pending.failed(id, "no bridge")
    pending = Hotdish::Remote::Installer::Pending.find(id).not_nil!
    pending.failed?.should be_true
    pending.error.should eq("no bridge")
    again = Hotdish::Remote::Installer::Pending.request_for(id).not_nil!
    again.password.should eq("hunter22pass")
    again.create_bridge.should be_true
    Hotdish::Remote::Installer::Pending.save(request).should eq(id)
    Hotdish::Remote::Installer::Pending.find(id).not_nil!.failed?.should be_false
    Hotdish::Remote::Installer::Pending.delete(id)
    Hotdish::Remote::Installer::Pending.all.should be_empty
  end
end
