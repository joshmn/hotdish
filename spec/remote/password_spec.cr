require "./remote_helper"

private HASH = "$6$saltstring$svn8UoSVapNtMuq1ukKS4tPQd8iKwSMHWjl/O817G3uBnIFNjnQJuesI68u4OTLiBFdcbYEdFCoEOfaS35inz1"

private class PasswordTestHost < SpecSupport::TestHost
  getter passwords = [] of {String, String, String?}

  def sets_vm_passwords? : Bool
    true
  end

  def set_user_password(name : String, user : String, password_hash : String?) : Nil
    @passwords << {name, user, password_hash}
  end
end

private def wired_host : {Hotdish::Remote::RemoteHost, Hotdish::Remote::Transport}
  host = Hotdish::Remote::RemoteHost.new(2_i64, "rack")
  local, remote = Hotdish::Remote::MemoryTransport.pair
  host.attach(local)
  spawn do
    while text = local.receive
      frame = Hotdish::Remote::Protocol.parse(text)
      host.complete(frame) if frame.is_a?(Hotdish::Remote::Protocol::Response) || frame.is_a?(Hotdish::Remote::Protocol::ErrorFrame)
    end
  end
  {host, remote}
end

private def next_request(transport : Hotdish::Remote::Transport) : Hotdish::Remote::Protocol::Request
  Hotdish::Remote::Protocol.parse(transport.receive(2.seconds).not_nil!).as(Hotdish::Remote::Protocol::Request)
end

private def dispatcher(host : Hotdish::Host) : Hotdish::Remote::Agent::Dispatcher
  Hotdish::Remote::Agent::Dispatcher.new(host, ->(_event : Hotdish::Remote::Protocol::JobEvent) { }, ->(_event : Hotdish::Remote::Protocol::JobEvent) { })
end

describe "remote VM passwords" do
  it "sends set_user_password with only the hash and says to update an old agent" do
    host, remote = wired_host
    seen = Channel(Hotdish::Remote::Protocol::Request).new(4)
    spawn do
      request = next_request(remote)
      seen.send(request)
      remote.send(Hotdish::Remote::Protocol::Response.new(request.id, JSON.parse("null")))
      request = next_request(remote)
      seen.send(request)
      remote.send(Hotdish::Remote::Protocol::ErrorFrame.new("error", "unknown method set_user_password", request.id))
    end
    host.set_user_password("web01", "ubuntu", HASH)
    sent = seen.receive
    sent.method.should eq("set_user_password")
    sent.params["name"].as_s.should eq("web01")
    sent.params["user"].as_s.should eq("ubuntu")
    sent.params["password_hash"].as_s.should eq(HASH)
    expect_raises(Hotdish::Remote::RemoteHost::OutdatedAgent, "update rack first, its agent is too old to set passwords on VMs") do
      host.set_user_password("web01", "ubuntu", nil)
    end
    seen.receive.params["password_hash"].raw.should be_nil
  end

  it "asks whether the agent can set passwords" do
    host, remote = wired_host
    spawn do
      request = next_request(remote)
      remote.send(Hotdish::Remote::Protocol::ErrorFrame.new("error", "unknown method vm_passwords_ready", request.id))
      request = next_request(remote)
      remote.send(Hotdish::Remote::Protocol::Response.new(request.id, JSON.parse("true")))
    end
    host.sets_vm_passwords?.should be_false
    host.sets_vm_passwords?.should be_true
  end

  it "won't hand a password to an agent that would ignore it" do
    host, remote = wired_host
    methods = Channel(String).new(4)
    spawn do
      request = next_request(remote)
      methods.send(request.method)
      remote.send(Hotdish::Remote::Protocol::ErrorFrame.new("error", "unknown method vm_passwords_ready", request.id))
    end
    spec = Hotdish::HostTypes::ProvisionSpec.new(
      name: "web01", vcpus: 1, ram_mb: 512_i64, disk_gb: 10_i64,
      image: Hotdish::HostTypes::ImageSpec.new("noble", "/img", "ubuntu24.04", "ubuntu", "amd64", "ubuntu", "qemu-guest-agent"),
      network: Hotdish::HostTypes::NetworkSpec.new("br0", "52:54:00:00:00:01", "10.0.0.5", 24, "10.0.0.1", ["1.1.1.1"]),
      username: "ubuntu", ssh_keys: ["ssh-ed25519 AAAA x"], hotdish_public_key: "ssh-ed25519 BBBB hd",
      tailscale_auth_key: nil, startup_scripts: [] of Hotdish::HostTypes::StartupScript, virt_type: "kvm",
      password_hash: HASH)
    expect_raises(Hotdish::Remote::RemoteHost::OutdatedAgent, /too old to set passwords/) do
      host.provision(spec, Hotdish::Jobs::MemoryReporter.new)
    end
    methods.receive.should eq("vm_passwords_ready")
    select
    when method = methods.receive
      fail "sent #{method} after the agent said it was too old"
    when timeout(100.milliseconds)
    end
  end

  it "answers the probe and passes the hash to the host on the agent side" do
    host = PasswordTestHost.new(2_i64, "rack")
    agent = dispatcher(host)
    ready = agent.handle(Hotdish::Remote::Protocol.request("vm_passwords_ready", nil, "probe"))
    ready.as(Hotdish::Remote::Protocol::Response).result.as_bool.should be_true
    answer = agent.handle(Hotdish::Remote::Protocol.request("set_user_password", {name: "web01", user: "ubuntu", password_hash: HASH}, "set"))
    answer.should be_a(Hotdish::Remote::Protocol::Response)
    agent.handle(Hotdish::Remote::Protocol.request("set_user_password", {name: "web01", user: "ubuntu", password_hash: nil}, "lock"))
    host.passwords.should eq([{"web01", "ubuntu", HASH}, {"web01", "ubuntu", nil}])
  end

  it "says no from a host that can't set passwords" do
    agent = dispatcher(SpecSupport::TestHost.new(2_i64, "rack"))
    agent.handle(Hotdish::Remote::Protocol.request("vm_passwords_ready", nil, "probe")).as(Hotdish::Remote::Protocol::Response).result.as_bool.should be_false
  end
end
