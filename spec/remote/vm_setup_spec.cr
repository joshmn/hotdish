require "./remote_helper"

class SetupAgentHost < SpecSupport::TestHost
  property discard : Bool = false

  def vm_features(name : String) : Hotdish::HostTypes::VmFeatures
    Hotdish::HostTypes::VmFeatures.new(discard: discard, running: true, pending_restart: discard)
  end

  def enable_vm_features(name : String) : Hotdish::HostTypes::VmFeatures
    @discard = true
    vm_features(name)
  end
end

private def answering(host : Hotdish::Remote::RemoteHost, &reply : Hotdish::Remote::Protocol::Request -> Hotdish::Remote::Protocol::Frame) : Channel(Hotdish::Remote::Protocol::Request)
  local, remote = Hotdish::Remote::MemoryTransport.pair
  host.attach(local)
  spawn do
    while text = local.receive
      frame = Hotdish::Remote::Protocol.parse(text)
      host.complete(frame) if frame.is_a?(Hotdish::Remote::Protocol::Response) || frame.is_a?(Hotdish::Remote::Protocol::ErrorFrame)
    end
  end
  seen = Channel(Hotdish::Remote::Protocol::Request).new(16)
  spawn do
    while text = remote.receive(2.seconds)
      request = Hotdish::Remote::Protocol.parse(text).as(Hotdish::Remote::Protocol::Request)
      seen.send(request)
      remote.send(reply.call(request).to_json)
    end
  rescue Hotdish::Remote::Transport::Timeout
  end
  seen
end

private def unknown(request : Hotdish::Remote::Protocol::Request) : Hotdish::Remote::Protocol::Frame
  Hotdish::Remote::Protocol::ErrorFrame.new("error", "unknown method #{request.method}", request.id)
end

private def dispatcher(host : Hotdish::Host) : Hotdish::Remote::Agent::Dispatcher
  Hotdish::Remote::Agent::Dispatcher.new(host, ->(_event : Hotdish::Remote::Protocol::JobEvent) { nil }, ->(_event : Hotdish::Remote::Protocol::JobEvent) { nil })
end

describe "VM setup over the agent connection" do
  it "refuses an old agent plainly" do
    host = Hotdish::Remote::RemoteHost.new(2_i64, "rack")
    answering(host) { |request| unknown(request) }
    expect_raises(Hotdish::Remote::RemoteHost::OutdatedAgent, "update rack first, its agent is too old to change how VMs are set up") do
      host.vm_features("web01")
    end
    expect_raises(Hotdish::Remote::RemoteHost::OutdatedAgent, /update rack first/) do
      host.enable_vm_features("web01")
    end
  end

  it "passes the agent's answer through" do
    host = Hotdish::Remote::RemoteHost.new(2_i64, "rack")
    seen = answering(host) do |request|
      Hotdish::Remote::Protocol::Response.new(request.id, JSON.parse(Hotdish::HostTypes::VmFeatures.new(discard: true, running: true, pending_restart: true).to_json))
    end
    features = host.enable_vm_features("web01")
    features.pending_restart.should be_true
    request = seen.receive
    request.method.should eq("enable_vm_features")
    request.params["name"].as_s.should eq("web01")
  end

  it "answers both methods on the agent side" do
    agent = dispatcher(SetupAgentHost.new(2_i64, "rack"))
    params = JSON.parse({name: "setup01"}.to_json)
    before = agent.handle(Hotdish::Remote::Protocol::Request.new("1", "vm_features", params)).as(Hotdish::Remote::Protocol::Response)
    before.result["discard"].as_bool.should be_false
    after = agent.handle(Hotdish::Remote::Protocol::Request.new("2", "enable_vm_features", params)).as(Hotdish::Remote::Protocol::Response)
    after.result["discard"].as_bool.should be_true
    after.result["pending_restart"].as_bool.should be_true
  end

  it "sends speed limits and treats an old agent as unable to set them" do
    host = Hotdish::Remote::RemoteHost.new(2_i64, "rack")
    answering(host) { |request| unknown(request) }
    host.sets_vm_limits?.should be_false
    expect_raises(Hotdish::Remote::RemoteHost::OutdatedAgent, "update rack first, its agent is too old to set speed limits") do
      host.set_vm_limits("web01", "52:54:00:aa:bb:10", Hotdish::HostTypes::VmLimits.new(net_in_mbit: 10))
    end
    newer = Hotdish::Remote::RemoteHost.new(3_i64, "shelf")
    seen = answering(newer) { |request| Hotdish::Remote::Protocol::Response.new(request.id, JSON.parse(request.method == "vm_limits_ready" ? "true" : "null")) }
    newer.sets_vm_limits?.should be_true
    newer.set_vm_limits("web01", "52:54:00:aa:bb:10", Hotdish::HostTypes::VmLimits.new(net_in_mbit: 10))
    seen.receive.method.should eq("vm_limits_ready")
    request = seen.receive
    request.method.should eq("set_vm_limits")
    request.params["limits"]["net_in_mbit"].as_i.should eq(10)
    request.params["mac"].as_s.should eq("52:54:00:aa:bb:10")
  end

  it "asks the agent what traffic shaping its kernel supports, and assumes it's fine on an older agent" do
    host = Hotdish::Remote::RemoteHost.new(2_i64, "rack")
    answering(host) { |request| unknown(request) }
    host.shaping.should eq(Hotdish::HostTypes::Shaping.new)
    newer = Hotdish::Remote::RemoteHost.new(3_i64, "shelf")
    answer = Hotdish::HostTypes::Shaping.new(inbound: true, outbound: false, missing: ["act_police"])
    seen = answering(newer) { |request| Hotdish::Remote::Protocol::Response.new(request.id, JSON.parse(answer.to_json)) }
    newer.shaping.should eq(answer)
    seen.receive.method.should eq("vm_shaping")
    Hotdish::Remote::Protocol::UNSTORED.includes?("vm_shaping").should be_true
    agent = dispatcher(SetupAgentHost.new(2_i64, "rack"))
    reply = agent.handle(Hotdish::Remote::Protocol::Request.new("1", "vm_shaping")).as(Hotdish::Remote::Protocol::Response)
    reply.result["outbound"].as_bool.should be_true
  end

  it "answers the limits methods on the agent side" do
    agent = dispatcher(SetupAgentHost.new(2_i64, "rack"))
    ready = agent.handle(Hotdish::Remote::Protocol::Request.new("1", "vm_limits_ready")).as(Hotdish::Remote::Protocol::Response)
    ready.result.as_bool.should be_true
    params = JSON.parse({name: "web01", mac: "52:54:00:aa:bb:10", limits: Hotdish::HostTypes::VmLimits.new(net_in_mbit: 10)}.to_json)
    set = agent.handle(Hotdish::Remote::Protocol::Request.new("2", "set_vm_limits", params))
    set.as(Hotdish::Remote::Protocol::ErrorFrame).message.should contain("too old to set speed limits")
  end

  it "reads features from an agent that doesn't send every field" do
    Hotdish::HostTypes::VmFeatures.from_json(%({"discard": true})).running.should be_false
  end
end
