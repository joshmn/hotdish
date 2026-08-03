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

  it "reads features from an agent that doesn't send every field" do
    Hotdish::HostTypes::VmFeatures.from_json(%({"discard": true})).running.should be_false
  end
end
