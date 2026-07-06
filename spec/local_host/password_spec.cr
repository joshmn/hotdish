require "../spec_helper"
require "yaml"
require "./support/builders"
require "./support/stubs"
require "./support/scripted_runner"
require "../../src/hotdish/local_host/local_host"

private HASH = "$6$saltstring$svn8UoSVapNtMuq1ukKS4tPQd8iKwSMHWjl/O817G3uBnIFNjnQJuesI68u4OTLiBFdcbYEdFCoEOfaS35inz1"

private def user_data(spec : Hotdish::HostTypes::ProvisionSpec) : YAML::Any
  YAML.parse(Hotdish::LocalHost::CloudInit.render(spec)[:user_data])
end

private def password_agent(reply : String = %({"return":{}})) : {Hotdish::LocalHost, SpecSupport::ScriptedRunner, Array(JSON::Any)}
  runner = SpecSupport::ScriptedRunner.new
  seen = [] of JSON::Any
  runner.handle do |command, args, input|
    next unless command == "virsh" && args[0]? == "-q"
    text = input.not_nil!
    request = JSON.parse(text.partition("'")[2].rpartition("'")[0])
    seen << request
    body = case request["execute"].as_s
           when "guest-set-user-password" then reply
           when "guest-exec"              then %({"return":{"pid":42}})
           when "guest-exec-status"       then %({"return":{"exited":true,"exitcode":0}})
           else                                %({"return":{}})
           end
    SpecSupport::ScriptedRunner.result("virsh # #{text.lines.first}\n#{body}\nvirsh # quit\n\n")
  end
  Hotdish::Shell.runner = runner
  host = Hotdish::LocalHost.new(1_i64, "local")
  host.agent.poll_interval = 1.millisecond
  {host, runner, seen}
end

describe "cloud-init user-data and passwords" do
  it "keeps the user locked and ssh keys only without a password" do
    data = user_data(SpecSupport::Builders.spec)
    user = data["users"][0]
    user["lock_passwd"].as_bool.should be_true
    user.as_h.has_key?(YAML::Any.new("passwd")).should be_false
    data["ssh_pwauth"].as_bool.should be_false
  end

  it "sets the hash and unlocks the user, with ssh passwords still off" do
    spec = SpecSupport::Builders.spec.copy_with(password_hash: HASH)
    data = user_data(spec)
    user = data["users"][0]
    user["lock_passwd"].as_bool.should be_false
    user["passwd"].as_s.should eq(HASH)
    user["sudo"].as_s.should eq("ALL=(ALL) NOPASSWD:ALL")
    data["ssh_pwauth"].as_bool.should be_false
  end

  it "turns on ssh passwords only when asked" do
    data = user_data(SpecSupport::Builders.spec.copy_with(password_hash: HASH, ssh_password: true))
    data["users"][0]["passwd"].as_s.should eq(HASH)
    data["ssh_pwauth"].as_bool.should be_true
  end

  it "refuses ssh passwords without a password, and anything that isn't a crypt hash" do
    expect_raises(Hotdish::LocalHost::CloudInit::Error, /has no password set/) do
      Hotdish::LocalHost::CloudInit.render(SpecSupport::Builders.spec.copy_with(ssh_password: true))
    end
    ["hunter2hunter2", "#{HASH}\nssh_pwauth: true", "$6$\"injected: true"].each do |bad|
      expect_raises(Hotdish::LocalHost::CloudInit::Error, /crypt hash/) do
        Hotdish::LocalHost::CloudInit.render(SpecSupport::Builders.spec.copy_with(password_hash: bad))
      end
    end
  end

  it "keeps the hash out of meta-data and network-config" do
    rendered = Hotdish::LocalHost::CloudInit.render(SpecSupport::Builders.spec.copy_with(password_hash: HASH))
    rendered[:meta_data].should_not contain("$6$")
    rendered[:network_config].should_not contain("$6$")
  end
end

describe "LocalHost#set_user_password" do
  it "sends the crypted hash to guest-set-user-password and keeps it out of the logs" do
    logs = IO::Memory.new
    Hotdish.setup_logging(Log::Severity::Debug, logs)
    begin
      host, _, seen = password_agent
      host.sets_vm_passwords?.should be_true
      host.set_user_password("web01", "ubuntu", HASH)
      request = seen.find { |entry| entry["execute"] == "guest-set-user-password" }.not_nil!
      arguments = request["arguments"]
      arguments["username"].as_s.should eq("ubuntu")
      arguments["crypted"].as_bool.should be_true
      Base64.decode_string(arguments["password"].as_s).should eq(HASH)
      logs.to_s.should_not contain(HASH)
      logs.to_s.should_not contain(Base64.strict_encode(HASH))
    ensure
      Hotdish.setup_logging(Log::Severity::Error, IO::Memory.new)
    end
  end

  it "locks the password with usermod when removing it" do
    host, _, seen = password_agent
    host.set_user_password("web01", "ubuntu", nil)
    exec = seen.find { |entry| entry["execute"] == "guest-exec" }.not_nil!
    exec["arguments"]["path"].as_s.should eq("usermod")
    exec["arguments"]["arg"].as_a.map(&.as_s).should eq(["-p", "!", "ubuntu"])
    seen.none? { |entry| entry["execute"] == "guest-set-user-password" }.should be_true
  end

  it "passes the guest's error along without the hash" do
    host, _, _ = password_agent(%({"error":{"class":"GenericError","desc":"child process has failed to set user password"}}))
    error = expect_raises(Hotdish::Host::Error, /failed to set user password/) do
      host.set_user_password("web01", "ubuntu", HASH)
    end
    error.message.to_s.should_not contain(HASH)
  end

  it "reports a missing guest agent as unavailable" do
    runner = SpecSupport::ScriptedRunner.new
    runner.agent_failure("error: Guest agent is not responding: QEMU guest agent is not connected")
    Hotdish::Shell.runner = runner
    host = Hotdish::LocalHost.new(1_i64, "local")
    expect_raises(Hotdish::Host::AgentUnavailable) { host.set_user_password("web01", "ubuntu", HASH) }
  end

  it "refuses bad usernames and hashes before touching the guest" do
    host, runner, _ = password_agent
    expect_raises(Hotdish::Host::Error, /isn't a valid username/) { host.set_user_password("web01", "root:x", HASH) }
    expect_raises(Hotdish::Host::Error, /crypt format/) { host.set_user_password("web01", "ubuntu", "plain") }
    runner.agent_calls.should be_empty
  end
end
