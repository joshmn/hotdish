require "./support/all"
require "yaml"

private def make_vm(host : VMSpec::StubHost, name : String = "web01") : Hotdish::VMs::VM
  vm, _ = Hotdish::VMs::Service.create(VMSpec.params(name, protect: false), VMSpec.actor)
  VMSpec.wait_idle
  host.calls.clear
  host.execs.clear
  Hotdish::VMs::Repo.find!(vm.id)
end

private def service : Hotdish::VMs::Service.class
  Hotdish::VMs::Service
end

describe Hotdish::VMs::Netplan do
  it "renders yaml that parses with the right keys" do
    text = Hotdish::VMs::Netplan.render("52:54:00:AA:bb:01", "10.0.0.7", 24, "10.0.0.1", ["1.1.1.1", "9.9.9.9"])
    yaml = YAML.parse(text)
    eth0 = yaml["network"]["ethernets"]["eth0"]
    yaml["network"]["version"].as_i.should eq(2)
    eth0["match"]["macaddress"].as_s.should eq("52:54:00:aa:bb:01")
    eth0["set-name"].as_s.should eq("eth0")
    eth0["addresses"].as_a.map(&.as_s).should eq(["10.0.0.7/24"])
    eth0["routes"].as_a.first["to"].as_s.should eq("default")
    eth0["routes"].as_a.first["via"].as_s.should eq("10.0.0.1")
    eth0["nameservers"]["addresses"].as_a.map(&.as_s).should eq(["1.1.1.1", "9.9.9.9"])
  end

  it "rejects bad input" do
    expect_raises(Hotdish::VMs::ValidationError) { Hotdish::VMs::Netplan.render("nope", "10.0.0.7", 24, "10.0.0.1", ["1.1.1.1"]) }
    expect_raises(Hotdish::VMs::ValidationError) { Hotdish::VMs::Netplan.render("52:54:00:aa:bb:01", "10.0.0", 24, "10.0.0.1", ["1.1.1.1"]) }
    expect_raises(Hotdish::VMs::ValidationError) { Hotdish::VMs::Netplan.render("52:54:00:aa:bb:01", "10.0.0.7", 40, "10.0.0.1", ["1.1.1.1"]) }
  end
end

private def run_key_script(script : String, args : Array(String), authorized : String?) : {Process::Status, String}
  dir = SpecSupport.tmpdir
  bin = File.join(dir, "bin")
  home = File.join(dir, "home")
  Dir.mkdir_p(bin)
  Dir.mkdir_p(home)
  File.write(File.join(bin, "getent"), "#!/bin/sh\necho \"$2:x:1000:1000::#{home}:/bin/bash\"\n", perm: 0o755)
  File.write(File.join(bin, "id"), "#!/bin/sh\necho users\n", perm: 0o755)
  File.write(File.join(bin, "chown"), "#!/bin/sh\nexit 0\n", perm: 0o755)
  File.write(File.join(bin, "install"), "#!/bin/sh\nfor last; do :; done\nmkdir -p \"$last\"\n", perm: 0o755)
  file = File.join(home, ".ssh", "authorized_keys")
  if authorized
    Dir.mkdir_p(File.dirname(file))
    File.write(file, authorized)
  end
  output = IO::Memory.new
  status = Process.run("bash", ["-c", script, "hotdish"] + args, env: {"PATH" => "#{bin}:#{ENV["PATH"]}"}, output: output, error: output)
  {status, File.exists?(file) ? File.read(file) : ""}
end

describe "guest key scripts" do
  key_a = "ssh-ed25519 AAAAblobA laptop"
  key_b = "ssh-ed25519 AAAAblobB desktop"

  it "appends a key to a file with no trailing newline without gluing lines together" do
    status, content = run_key_script(Hotdish::VMs::GuestScripts::SSHKeys::AUTHORIZE, ["ubuntu", key_b, "AAAAblobB"], key_a)
    status.success?.should be_true
    content.should eq("#{key_a}\n#{key_b}\n")
  end

  it "creates the file and is idempotent" do
    status, content = run_key_script(Hotdish::VMs::GuestScripts::SSHKeys::AUTHORIZE, ["ubuntu", key_a, "AAAAblobA"], nil)
    status.success?.should be_true
    content.should eq("#{key_a}\n")
    status, content = run_key_script(Hotdish::VMs::GuestScripts::SSHKeys::AUTHORIZE, ["ubuntu", key_a, "AAAAblobA"], content)
    content.should eq("#{key_a}\n")
  end

  it "does not treat a blob that is only a substring of another key as present" do
    longer = "ssh-ed25519 AAAAblobAextra other\n"
    _, content = run_key_script(Hotdish::VMs::GuestScripts::SSHKeys::AUTHORIZE, ["ubuntu", key_a, "AAAAblobA"], longer)
    content.should eq("#{longer}#{key_a}\n")
  end

  it "revokes keys with an options prefix and leaves the others" do
    existing = "#{key_b}\ncommand=\"/bin/true\",no-pty ssh-ed25519 AAAAblobA laptop\n#{key_a}\n"
    status, content = run_key_script(Hotdish::VMs::GuestScripts::SSHKeys::REVOKE, ["ubuntu", "AAAAblobA"], existing)
    status.success?.should be_true
    content.should eq("#{key_b}\n")
  end

  it "revokes cleanly when the key is the only line or the file is missing" do
    _, content = run_key_script(Hotdish::VMs::GuestScripts::SSHKeys::REVOKE, ["ubuntu", "AAAAblobA"], key_a)
    content.should eq("")
    status, _ = run_key_script(Hotdish::VMs::GuestScripts::SSHKeys::REVOKE, ["ubuntu", "AAAAblobA"], nil)
    status.success?.should be_true
  end
end

describe Hotdish::VMs::Service do
  describe "change_ip" do
    it "raises AgentDeadError pointing at the VNC console when the agent is dead" do
      host = VMSpec.setup
      VMSpec.seed_pool
      vm = make_vm(host)
      host.agent_alive = false
      error = expect_raises(Hotdish::VMs::AgentDeadError) { service.change_ip(vm, nil, VMSpec.actor) }
      error.message.to_s.should contain("VNC console")
      Hotdish::VMs::IpPool.free_count(1_i64).should eq(12)
      Hotdish::Jobs.recent.count { |job| job.kind == "vm.change_ip" }.should eq(0)
    end

    it "writes netplan, applies it, waits for the address, updates the filter and releases the old address" do
      host = VMSpec.setup
      VMSpec.seed_pool
      vm = make_vm(host)
      old = vm.ip_address.not_nil!
      host.apply_switches_address = "10.0.0.9"
      job_id = service.change_ip(vm, "10.0.0.9", VMSpec.actor)
      VMSpec.wait_idle

      Hotdish::Jobs.find(job_id).not_nil!.status.should eq("succeeded")
      written = host.written["/etc/netplan/50-hotdish.yaml"]
      written[1].should eq(0o600)
      YAML.parse(written[0])["network"]["ethernets"]["eth0"]["addresses"].as_a.first.as_s.should eq("10.0.0.9/28")
      host.execs.should contain(["netplan", "apply"])
      host.filters.should eq([{"web01", vm.mac, ["10.0.0.9"]}])
      fresh = Hotdish::VMs::Repo.find!(vm.id)
      fresh.ip_address.should eq("10.0.0.9")
      Hotdish::VMs::IpPool.find_address?(1_i64, old).not_nil!.state.should eq("free")
      Hotdish::VMs::IpPool.address_for(vm.id).not_nil!.state.should eq("used")
    end

    it "picks the next free address when none is given" do
      host = VMSpec.setup
      VMSpec.seed_pool
      vm = make_vm(host)
      host.apply_switches_address = "10.0.0.3"
      service.change_ip(vm, nil, VMSpec.actor)
      VMSpec.wait_idle
      Hotdish::VMs::Repo.find!(vm.id).ip_address.should eq("10.0.0.3")
    end

    it "rolls back and frees the new address when it never shows up" do
      host = VMSpec.setup
      VMSpec.seed_pool
      vm = make_vm(host)
      old = vm.ip_address
      job_id = service.change_ip(vm, "10.0.0.9", VMSpec.actor)
      VMSpec.wait_idle
      Hotdish::Jobs.find(job_id).not_nil!.status.should eq("failed")
      Hotdish::VMs::Repo.find!(vm.id).ip_address.should eq(old)
      Hotdish::VMs::IpPool.find_address?(1_i64, "10.0.0.9").not_nil!.state.should eq("free")
      host.filters.map(&.[2]).should eq([[old.not_nil!]])
      YAML.parse(host.written["/etc/netplan/50-hotdish.yaml"][0])["network"]["ethernets"]["eth0"]["addresses"].as_a.first.as_s.should start_with(old.not_nil!)
    end

    it "doesn't say the old config is back when the guest refused it" do
      host = VMSpec.setup
      VMSpec.seed_pool
      vm = make_vm(host)
      host.exec_timeout_on_netplan = false
      host.exec_handler = ->(argv : Array(String)) { Hotdish::HostTypes::ExecResult.new(argv == ["netplan", "apply"] ? 1 : 0, "", "bad yaml") }
      job_id = service.change_ip(vm, "10.0.0.9", VMSpec.actor)
      VMSpec.wait_idle
      log = Hotdish::Jobs.find(job_id).not_nil!.log
      log.should contain("couldn't restore the previous network config")
      log.should_not contain("restored the previous network config")
    end

    it "keeps the new address when a step after the switch fails" do
      host = VMSpec.setup
      VMSpec.seed_pool
      vm = make_vm(host)
      host.apply_switches_address = "10.0.0.9/28"
      Hotdish.db.writer.exec("CREATE TRIGGER no_done_audit BEFORE INSERT ON audit_log WHEN NEW.action = 'vm.changed_ip' BEGIN SELECT RAISE(ABORT, 'audit is down'); END")
      service.change_ip(vm, "10.0.0.9", VMSpec.actor)
      VMSpec.wait_idle
      Hotdish::VMs::Repo.find!(vm.id).ip_address.should eq("10.0.0.9")
      Hotdish::VMs::IpPool.find_address?(1_i64, "10.0.0.9").not_nil!.state.should eq("used")
    end

    it "refuses while a reserved address from an earlier change is still held" do
      host = VMSpec.setup
      VMSpec.seed_pool
      vm = make_vm(host)
      Hotdish::VMs::IpPool.reserve(1_i64, vm.id)
      expect_raises(Hotdish::VMs::Error, /is still reserved for/) { service.change_ip(vm, nil, VMSpec.actor) }
    end

    it "refuses the address it already has and taken addresses" do
      host = VMSpec.setup
      VMSpec.seed_pool
      vm = make_vm(host)
      make_vm(host, "web02")
      expect_raises(Hotdish::VMs::ValidationError, /already uses/) { service.change_ip(vm, vm.ip_address, VMSpec.actor) }
      other = Hotdish::VMs::Repo.find_by_name!("web02").ip_address
      expect_raises(Hotdish::VMs::ValidationError, /already in use/) { service.change_ip(vm, other, VMSpec.actor) }
    end

    it "raises PoolEmptyError when no address is left" do
      host = VMSpec.setup
      VMSpec.seed_pool(cidr: "10.0.0.0/30", gateway: "10.0.0.1")
      vm = make_vm(host)
      expect_raises(Hotdish::VMs::PoolEmptyError) { service.change_ip(vm, nil, VMSpec.actor) }
    end
  end

  describe "run_command" do
    it "runs through bash -lc and audits the command, exit code and output" do
      host = VMSpec.setup
      VMSpec.seed_pool
      vm = make_vm(host)
      host.exec_handler = ->(argv : Array(String)) { Hotdish::HostTypes::ExecResult.new(3, "x" * 5000, "oops") }
      result = service.run_command(vm, "uptime && false", VMSpec.actor)
      result.exit_code.should eq(3)
      host.execs.last.should eq(["/bin/bash", "-lc", "uptime && false"])
      row = Hotdish.db.reader.query_one("SELECT details, result FROM audit_log WHERE action = 'vm.run_command'", as: {String, String})
      details = JSON.parse(row[0])
      details["command"].as_s.should eq("uptime && false")
      details["exit_code"].as_s.should eq("3")
      details["output"].as_s.bytesize.should eq(4096)
      row[1].should eq("failed")
    end

    it "turns an unreachable agent into a VMs error" do
      host = VMSpec.setup
      VMSpec.seed_pool
      vm = make_vm(host)
      host.agent_alive = false
      expect_raises(Hotdish::VMs::Error, /couldn't run/) { service.run_command(vm, "ls", VMSpec.actor) }
    end

    it "refuses an empty command" do
      host = VMSpec.setup
      VMSpec.seed_pool
      vm = make_vm(host)
      expect_raises(Hotdish::VMs::ValidationError) { service.run_command(vm, "  ", VMSpec.actor) }
    end
  end

  describe "ssh keys" do
    it "pushes and revokes through the guest exec" do
      host = VMSpec.setup
      VMSpec.seed_pool
      vm = make_vm(host)
      key = VMSpec.seed_key("laptop")
      service.push_ssh_key(vm, key.id, VMSpec.actor)
      push = host.execs.last
      push[0, 3].should eq(["/bin/bash", "-c", Hotdish::VMs::GuestScripts::SSHKeys::AUTHORIZE])
      push[4, 3].should eq(["ubuntu", key.public_key, "AAAAC3NzaC1lZDI1NTE5AAAAIOMqqetwdRsQSdUQ7CgrKHZxkY5vQS0cYQ7vYUJPnWvA"])
      service.revoke_ssh_key(vm, key.id, VMSpec.actor)
      revoke = host.execs.last
      revoke[2].should eq(Hotdish::VMs::GuestScripts::SSHKeys::REVOKE)
      revoke[4, 2].should eq(["ubuntu", "AAAAC3NzaC1lZDI1NTE5AAAAIOMqqetwdRsQSdUQ7CgrKHZxkY5vQS0cYQ7vYUJPnWvA"])
      Hotdish.db.reader.scalar("SELECT COUNT(*) FROM audit_log WHERE action IN ('vm.push_ssh_key', 'vm.revoke_ssh_key') AND result = 'ok'").as(Int64).should eq(2)
    end

    it "fails clearly when the guest script fails" do
      host = VMSpec.setup
      VMSpec.seed_pool
      vm = make_vm(host)
      key = VMSpec.seed_key("laptop")
      host.exec_handler = ->(argv : Array(String)) { Hotdish::HostTypes::ExecResult.new(1, "", "no such user: ubuntu") }
      expect_raises(Hotdish::VMs::Error, /no such user/) { service.push_ssh_key(vm, key.id, VMSpec.actor) }
    end

    it "has bash scripts that parse" do
      [Hotdish::VMs::GuestScripts::SSHKeys::AUTHORIZE, Hotdish::VMs::GuestScripts::SSHKeys::REVOKE, Hotdish::VMs::GuestOs::DEMOTE_CLOUD_INIT_NETPLAN].each do |script|
        status = Process.run("bash", ["-n", "-c", script])
        status.success?.should be_true
      end
    end
  end

  describe "refresh_guest_info" do
    it "picks the 100.x address on tailscale0" do
      host = VMSpec.setup
      VMSpec.seed_pool
      vm = make_vm(host)
      host.interfaces["web01"] = [
        Hotdish::HostTypes::GuestInterface.new("eth0", nil, ["10.0.0.3/28"]),
        Hotdish::HostTypes::GuestInterface.new("tailscale0", nil, ["fd7a:115c:a1e0::1/128", "100.64.5.6/32"]),
      ]
      service.refresh_guest_info(vm)
      Hotdish::VMs::Repo.find!(vm.id).tailscale_ip.should eq("100.64.5.6")
    end

    it "stores the tailscale device id matching the address" do
      host = VMSpec.setup
      VMSpec.seed_pool
      vm = make_vm(host)
      client = SpecSupport::FakeTailscale.install
      client.devices << SpecSupport::FakeTailscale.device("dev-a", "web01", ["100.1.1.1"], true)
      client.devices << SpecSupport::FakeTailscale.device("dev-b", "web01", ["100.101.102.103"], true)
      service.refresh_guest_info(vm)
      Hotdish::VMs::Repo.find!(vm.id).tailscale_device_id.should eq("dev-b")
    end

    it "ignores addresses outside the tailscale range and tolerates a dead agent" do
      host = VMSpec.setup
      VMSpec.seed_pool
      vm = make_vm(host)
      service.tailscale_ip?("100.128.0.1").should be_false
      service.tailscale_ip?("100.127.255.255").should be_true
      service.tailscale_ip?("10.0.0.3").should be_false
      host.agent_alive = false
      service.refresh_guest_info(vm)
      Hotdish::VMs::Repo.find!(vm.id).tailscale_ip.should eq("100.101.102.103")
    end
  end
end

describe "integration jobs" do
  it "records a failed removal in the audit log" do
    host = VMSpec.setup
    VMSpec.seed_pool
    vm = make_vm(host)
    host.exec_handler = ->(argv : Array(String)) { Hotdish::HostTypes::ExecResult.new(argv.first == "timeout" ? 1 : 0, "", "") }
    Hotdish::VMs::Service.remove_integration(vm, "signoz", VMSpec.actor)
    VMSpec.wait_idle
    Hotdish.db.reader.query_one("SELECT result FROM audit_log WHERE action = 'vm.integration_removed'", as: String).should eq("failed")
  end
end
