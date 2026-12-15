require "./remote_helper"

class ConfigAgentHost < SpecSupport::TestHost
  property saved : Hotdish::HostTypes::VmSetup = Hotdish::HostTypes::VmSetup.new(vcpus: 2, ram_mb: 2048_i64, cpu_mode: "host-model")
  property autostart : Bool = true

  def vm_config(name : String) : Hotdish::HostTypes::VmConfig
    Hotdish::HostTypes::VmConfig.new(saved: saved, running: saved.copy_with(cpu_mode: "custom", cpu_model: "EPYC"), autostart: autostart, kvm: true)
  end

  def change_vm_config(name : String, change : Hotdish::HostTypes::VmConfigChange) : Hotdish::HostTypes::VmConfig
    change.cpu_mode.try { |mode| @saved = saved.copy_with(cpu_mode: mode) }
    change.watchdog.try { |on| @saved = saved.copy_with(watchdog: on) }
    change.autostart.try { |on| @autostart = on }
    vm_config(name)
  end
end

class NumaAgentHost < ConfigAgentHost
  property pin : Hotdish::HostTypes::NumaPin? = nil
  NODES = [Hotdish::HostTypes::NumaNode.new(0, "0-3", 4096_i64), Hotdish::HostTypes::NumaNode.new(1, "4-7", 4096_i64)]

  def vm_config(name : String) : Hotdish::HostTypes::VmConfig
    placement = pin.try { |chosen| chosen.node }.try do |id|
      node = NODES.find!(&.id.==(id))
      Hotdish::HostTypes::CpuPlacement.new(cpuset: node.cpus, emulator_pin: node.cpus, memory_mode: "strict", memory_nodes: id.to_s)
    end
    setup = saved.copy_with(placement: placement || Hotdish::HostTypes::CpuPlacement.new)
    Hotdish::HostTypes::VmConfig.new(saved: setup, running: nil, autostart: autostart, kvm: true, numa_nodes: NODES)
  end

  def change_vm_config(name : String, change : Hotdish::HostTypes::VmConfigChange) : Hotdish::HostTypes::VmConfig
    change.numa.try { |chosen| @pin = chosen }
    vm_config(name)
  end
end

private def config_answering(host : Hotdish::Remote::RemoteHost, &reply : Hotdish::Remote::Protocol::Request -> Hotdish::Remote::Protocol::Frame) : Channel(Hotdish::Remote::Protocol::Request)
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

private def config_dispatcher(host : Hotdish::Host) : Hotdish::Remote::Agent::Dispatcher
  Hotdish::Remote::Agent::Dispatcher.new(host, ->(_event : Hotdish::Remote::Protocol::JobEvent) { nil }, ->(_event : Hotdish::Remote::Protocol::JobEvent) { nil })
end

describe "VM config over the agent connection" do
  it "refuses an old agent plainly" do
    host = Hotdish::Remote::RemoteHost.new(2_i64, "rack")
    config_answering(host) { |request| Hotdish::Remote::Protocol::ErrorFrame.new("error", "unknown method #{request.method}", request.id) }
    expect_raises(Hotdish::Remote::RemoteHost::OutdatedAgent, /update rack first, its agent is too old to change a VM's CPU model/) do
      host.vm_config("web01")
    end
    expect_raises(Hotdish::Remote::RemoteHost::OutdatedAgent, /update rack first/) do
      host.change_vm_config("web01", Hotdish::HostTypes::VmConfigChange.new(autostart: false))
    end
  end

  it "sends the change and passes the agent's answer through" do
    host = Hotdish::Remote::RemoteHost.new(2_i64, "rack")
    agent = ConfigAgentHost.new(2_i64, "rack")
    seen = config_answering(host) do |request|
      config_dispatcher(agent).handle(request)
    end
    config = host.change_vm_config("web01", Hotdish::HostTypes::VmConfigChange.new(cpu_mode: "host-passthrough", autostart: false))
    config.saved.cpu_mode.should eq("host-passthrough")
    config.running.not_nil!.cpu_model.should eq("EPYC")
    config.autostart.should be_false
    request = seen.receive
    request.method.should eq("change_vm_config")
    request.params["name"].as_s.should eq("web01")
    request.params["change"]["cpu_mode"].as_s.should eq("host-passthrough")
    request.params["change"]["watchdog"]?.should be_nil
    host.vm_config("web01").saved.cpu_mode.should eq("host-passthrough")
    seen.receive.method.should eq("vm_config")
  end

  it "carries a NUMA pin and the host's nodes across the connection" do
    host = Hotdish::Remote::RemoteHost.new(2_i64, "rack")
    agent = NumaAgentHost.new(2_i64, "rack")
    seen = config_answering(host) do |request|
      config_dispatcher(agent).handle(request)
    end
    config = host.change_vm_config("web01", Hotdish::HostTypes::VmConfigChange.new(numa: Hotdish::HostTypes::NumaPin.new(1, true)))
    agent.pin.should eq(Hotdish::HostTypes::NumaPin.new(1, true))
    config.numa_nodes.not_nil!.map(&.cpus).should eq(["0-3", "4-7"])
    config.saved.numa_node(config.numa_nodes.not_nil!).try(&.id).should eq(1)
    seen.receive.params["change"]["numa"]["node"].as_i.should eq(1)
  end

  it "reads a reply from an agent that doesn't know NUMA as no nodes reported" do
    json = %({"saved":{"vcpus":2,"ram_mb":2048,"cpu_mode":"host-model"},"running":null,"autostart":true,"kvm":true})
    config = Hotdish::HostTypes::VmConfig.from_json(json)
    config.numa_nodes.should be_nil
    config.saved.placement.pinned?.should be_false
  end

  it "reads without storing and keeps changes in the journal" do
    Hotdish::Remote::Protocol::UNSTORED.includes?("vm_config").should be_true
    Hotdish::Remote::Protocol::UNSTORED.includes?("change_vm_config").should be_false
    Hotdish::Remote::Protocol::TIMEOUTS.has_key?("vm_config").should be_true
    Hotdish::Remote::Protocol::TIMEOUTS.has_key?("change_vm_config").should be_true
  end

  it "says an agent without the methods is too old on the agent side" do
    agent = config_dispatcher(SpecSupport::TestHost.new(2_i64, "rack"))
    reply = agent.handle(Hotdish::Remote::Protocol::Request.new("1", "vm_config", JSON.parse({name: "web01"}.to_json)))
    reply.as(Hotdish::Remote::Protocol::ErrorFrame).message.should contain("too old to check this")
  end
end
