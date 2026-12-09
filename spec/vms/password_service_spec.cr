require "./support/all"
require "../../src/hotdish/fake_host/fake_host"

module VMSpec
  class PasswordHost < StubHost
    property passwords_ok = true
    getter set_passwords = [] of {String, String, String?}

    def sets_vm_passwords? : Bool
      @passwords_ok
    end

    def set_user_password(name : String, user : String, password_hash : String?) : Nil
      raise Hotdish::Host::Error.new(passwords_too_old) unless @passwords_ok
      raise Hotdish::Host::AgentUnavailable.new("agent is not answering") unless agent_alive
      @set_passwords << {name, user, password_hash}
    end
  end
end

private def stored_text : String
  parts = [] of String
  Hotdish.db.reader.query_each("SELECT details FROM audit_log") { |rs| parts << rs.read(String) }
  Hotdish.db.reader.query_each("SELECT params || ' ' || log || ' ' || COALESCE(error, '') || ' ' || COALESCE((SELECT group_concat(line, ' ') FROM job_lines WHERE job_id = jobs.id), '') FROM jobs") { |rs| parts << rs.read(String) }
  Hotdish.db.reader.query_each("SELECT COALESCE(created_with, '') || ' ' || notes FROM vms") { |rs| parts << rs.read(String) }
  parts.join("\n")
end

private def audit_details(action : String) : Array(Hash(String, String))
  rows = [] of Hash(String, String)
  Hotdish.db.reader.query_each("SELECT details FROM audit_log WHERE action = ? ORDER BY id", action) do |rs|
    rows << Hash(String, String).from_json(rs.read(String))
  end
  rows
end

private def password_params(name : String = "web01", password : String? = nil, password_hash : String? = nil, ssh_password : Bool = false) : Hotdish::VMs::Service::CreateParams
  VMSpec.params(name, protect: false).copy_with(password: password, password_hash: password_hash, ssh_password: ssh_password)
end

private def password_host : VMSpec::PasswordHost
  host = VMSpec::PasswordHost.new
  VMSpec.setup(host)
  VMSpec.seed_pool
  host
end

describe "VM passwords" do
  before_each { Hotdish::VMs::Password.rounds = 1000 }
  after_each { Hotdish::VMs::Password.rounds = Hotdish::VMs::Password::ROUNDS }

  describe "at create" do
    it "sends only a $6$ hash to the host and records that a password is set" do
      host = password_host
      vm, _ = Hotdish::VMs::Service.create(password_params(password: "correct horse battery"), VMSpec.actor)
      VMSpec.wait_idle
      spec = host.provisioned.first
      hash = spec.password_hash.as(String)
      hash.should start_with("$6$rounds=1000$")
      Hotdish::VMs::Password.crypt("correct horse battery", hash).should eq(hash)
      spec.ssh_password.should be_false
      spec.to_json.should_not contain("correct horse battery")
      state = Hotdish::VMs::Passwords.state(vm.id)
      state.set?.should be_true
      state.ssh.should be_false
      audit_details("vm.create").last["password"].should eq("set")
      audit_details("vm.create").last.has_key?("ssh_password").should be_false
      text = stored_text
      text.should_not contain("correct horse battery")
      text.should_not contain(hash)
      text.should_not contain(hash.split('$').last)
    end

    it "passes a hash through and turns on ssh with a password when asked" do
      host = password_host
      hash = Hotdish::VMs::Password.crypt("another secret", "$6$abcdefgh")
      vm, _ = Hotdish::VMs::Service.create(password_params(password_hash: hash, ssh_password: true), VMSpec.actor)
      VMSpec.wait_idle
      host.provisioned.first.password_hash.should eq(hash)
      host.provisioned.first.ssh_password.should be_true
      Hotdish::VMs::Passwords.state(vm.id).ssh.should be_true
      audit_details("vm.create").last["ssh_password"].should eq("on")
      stored_text.should_not contain(hash)
    end

    it "leaves the password out when none is asked for" do
      host = password_host
      vm, _ = Hotdish::VMs::Service.create(password_params, VMSpec.actor)
      VMSpec.wait_idle
      host.provisioned.first.password_hash.should be_nil
      host.provisioned.first.ssh_password.should be_false
      Hotdish::VMs::Passwords.state(vm.id).kind.should be_nil
      audit_details("vm.create").last.has_key?("password").should be_false
    end

    it "refuses ssh with a password and no password, and both kinds at once" do
      password_host
      expect_raises(Hotdish::VMs::ValidationError, /SSH password login is on but no password is set/) do
        Hotdish::VMs::Service.create(password_params(ssh_password: true), VMSpec.actor)
      end
      expect_raises(Hotdish::VMs::ValidationError, /send either password or password_hash, not both/) do
        Hotdish::VMs::Service.create(password_params(password: "long enough", password_hash: Hotdish::VMs::Password.crypt("x", "$6$salt")), VMSpec.actor)
      end
      expect_raises(Hotdish::VMs::ValidationError, /crypt hash/) do
        Hotdish::VMs::Service.create(password_params(password_hash: "plaintext-password"), VMSpec.actor)
      end
      expect_raises(Hotdish::VMs::ValidationError, /at least 8/) do
        Hotdish::VMs::Service.create(password_params(password: "short"), VMSpec.actor)
      end
      Hotdish.db.reader.scalar("SELECT COUNT(*) FROM vms").should eq(0)
    end

    it "refuses plainly when the host's agent is too old and creates nothing" do
      host = password_host
      host.passwords_ok = false
      expect_raises(Hotdish::VMs::ValidationError, /update local first, its agent is too old to set passwords on VMs/) do
        Hotdish::VMs::Service.create(password_params(password: "correct horse battery"), VMSpec.actor)
      end
      Hotdish.db.reader.scalar("SELECT COUNT(*) FROM vms").should eq(0)
      host.provisioned.should be_empty
      Hotdish::VMs::Service.create(password_params, VMSpec.actor)
      VMSpec.wait_idle
      host.provisioned.size.should eq(1)
    end
  end

  describe "reset and remove" do
    it "sets a new hash through the host and audits how, never the value" do
      host = password_host
      vm, _ = Hotdish::VMs::Service.create(password_params, VMSpec.actor)
      VMSpec.wait_idle
      Hotdish::VMs::Service.reset_password(vm, "new password here", nil, VMSpec.actor)
      name, user, hash = host.set_passwords.last
      name.should eq("web01")
      user.should eq("ubuntu")
      Hotdish::VMs::Password.crypt("new password here", hash.as(String)).should eq(hash)
      Hotdish::VMs::Passwords.state(vm.id).set?.should be_true
      audit_details("vm.reset_password").last.should eq({"how" => "typed"})
      Hotdish::VMs::Service.reset_password(vm, "generated-pass-word", nil, VMSpec.actor, true)
      audit_details("vm.reset_password").last.should eq({"how" => "generated"})
      text = stored_text
      text.should_not contain("new password here")
      text.should_not contain("generated-pass-word")
      host.set_passwords.each { |entry| text.should_not contain(entry[2].as(String)) }
    end

    it "removes the password by locking it" do
      host = password_host
      vm, _ = Hotdish::VMs::Service.create(password_params(password: "correct horse battery"), VMSpec.actor)
      VMSpec.wait_idle
      Hotdish::VMs::Service.remove_password(vm, VMSpec.actor)
      host.set_passwords.last.should eq({"web01", "ubuntu", nil})
      Hotdish::VMs::Passwords.state(vm.id).removed?.should be_true
      audit_details("vm.remove_password").size.should eq(1)
    end

    it "says plainly when the vm is off or the guest agent isn't answering" do
      host = password_host
      vm, _ = Hotdish::VMs::Service.create(password_params, VMSpec.actor)
      VMSpec.wait_idle
      host.power("web01", Hotdish::HostTypes::PowerAction::ForceOff)
      expect_raises(Hotdish::VMs::Error, "web01 isn't running. Start it and try again") do
        Hotdish::VMs::Service.reset_password(vm, "new password here", nil, VMSpec.actor)
      end
      host.power("web01", Hotdish::HostTypes::PowerAction::Start)
      host.agent_alive = false
      expect_raises(Hotdish::VMs::AgentDeadError, /guest agent on web01 isn't answering/) do
        Hotdish::VMs::Service.remove_password(vm, VMSpec.actor)
      end
      host.set_passwords.should be_empty
      Hotdish::VMs::Passwords.state(vm.id).kind.should be_nil
      audit_details("vm.reset_password").last["error"].should contain("isn't running")
    end

    it "names the update when the agent is too old" do
      host = password_host
      vm, _ = Hotdish::VMs::Service.create(password_params, VMSpec.actor)
      VMSpec.wait_idle
      host.passwords_ok = false
      expect_raises(Hotdish::VMs::Error, /too old to set passwords/) do
        Hotdish::VMs::Service.reset_password(vm, "new password here", nil, VMSpec.actor)
      end
    end

    it "is forgotten after a reinstall" do
      password_host
      vm, _ = Hotdish::VMs::Service.create(password_params(password: "correct horse battery", ssh_password: true), VMSpec.actor)
      VMSpec.wait_idle
      Hotdish::VMs::Service.reinstall(vm, Hotdish::VMs::Service::ReinstallParams.new, "web01", VMSpec.actor)
      VMSpec.wait_idle
      state = Hotdish::VMs::Passwords.state(vm.id)
      state.kind.should be_nil
      state.ssh.should be_false
    end
  end

  describe "on the fake host" do
    it "creates with a password, then resets and removes it" do
      VMSpec.setup
      fake = Hotdish::FakeHost.new(1_i64, "local", 0.0, 7)
      Hotdish::Hosts.clear
      Hotdish::Hosts.register(fake)
      VMSpec.seed_pool
      vm, _ = Hotdish::VMs::Service.create(password_params("app01", password: "first password", ssh_password: true), VMSpec.actor)
      VMSpec.wait_idle
      first = fake.password_of("app01", "ubuntu").as(String)
      Hotdish::VMs::Password.crypt("first password", first).should eq(first)
      fake.ssh_password?("app01").should be_true
      Hotdish::VMs::Service.reset_password(Hotdish::VMs::Repo.find!(vm.id), "second password", nil, VMSpec.actor)
      second = fake.password_of("app01", "ubuntu").as(String)
      Hotdish::VMs::Password.crypt("second password", second).should eq(second)
      Hotdish::VMs::Service.remove_password(Hotdish::VMs::Repo.find!(vm.id), VMSpec.actor)
      fake.password_of("app01", "ubuntu").should eq("!")
      fake.power("app01", Hotdish::HostTypes::PowerAction::ForceOff)
      expect_raises(Hotdish::VMs::Error, /isn't running/) do
        Hotdish::VMs::Service.reset_password(Hotdish::VMs::Repo.find!(vm.id), "third password", nil, VMSpec.actor)
      end
    end
  end
end
