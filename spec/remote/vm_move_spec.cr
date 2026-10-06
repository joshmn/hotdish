require "./remote_helper"

private def move_rig : {Hotdish::Remote::RemoteHost, Hotdish::Remote::Transport}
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

private def move_keys : Hotdish::HostTypes::MoveKeys
  Hotdish::HostTypes::MoveKeys.new("ca pem", "cert pem", "secret key pem", "ab" * 32)
end

describe "moving vms between remote hosts" do
  it "tells you which agent version can move vms when the agent is too old" do
    host, remote = move_rig
    spawn do
      request = next_request(remote)
      remote.send(Hotdish::Remote::Protocol::ErrorFrame.new("error", "unknown method #{request.method}", request.id))
    end
    error = expect_raises(Hotdish::Remote::RemoteHost::OutdatedAgent) { host.move_info }
    error.message.to_s.should eq("update rack to #{Hotdish::HostTypes::MOVE_AGENT_VERSION} or newer first, its agent is too old to move VMs")
  end

  it "passes other errors through as they are" do
    host, remote = move_rig
    spawn do
      request = next_request(remote)
      remote.send(Hotdish::Remote::Protocol::ErrorFrame.new("error", "rack already has a VM named app1", request.id))
    end
    expect_raises(Hotdish::Host::Error, "rack already has a VM named app1") { host.move_source("app1") }
  end

  it "sends a probe as a plain call and reads the transfer back" do
    host, remote = move_rig
    seen = Channel(Hotdish::Remote::Protocol::Request).new(1)
    spawn do
      request = next_request(remote)
      seen.send(request)
      remote.send(Hotdish::Remote::Protocol::Response.new(request.id, JSON.parse(Hotdish::HostTypes::MoveTransfer.new("100.64.0.3", 1000_i64, "abc", 0.5).to_json)))
    end
    send = Hotdish::HostTypes::MoveSend.new("app1", "probe", "token", move_keys, ["100.64.0.3"], 8042, nil, 1, 5)
    result = host.move_send(send, Hotdish::Jobs::MemoryReporter.new)
    result.rate.should eq(2000)
    request = seen.receive
    request.method.should eq("move_send")
    request.params["job_id"].as_i64.should eq(0)
    request.params["request"]["addresses"].as_a.map(&.as_s).should eq(["100.64.0.3"])
  end

  it "sends the disk files to throw away, and old agents read the call without them" do
    host, remote = move_rig
    seen = Channel(Hotdish::Remote::Protocol::Request).new(1)
    spawn do
      request = next_request(remote)
      seen.send(request)
      remote.send(Hotdish::Remote::Protocol::Response.new(request.id, JSON.parse("null")))
    end
    host.move_discard("app1", true, ["app1.qcow2", "app1_data.qcow2"])
    request = seen.receive
    request.params["files"].as_a.map(&.as_s).should eq(["app1.qcow2", "app1_data.qcow2"])
    old = NamedTuple(name: String, domain: Bool).from_json(request.params.to_json)
    old.should eq({name: "app1", domain: true})
    Hotdish::Remote::Protocol::Params::MoveDiscard.from_json(%({"name": "app1", "domain": false}))[:files].should be_nil
  end

  it "reads a move source from an old agent as one disk" do
    source = Hotdish::HostTypes::MoveSource.from_json(%({"xml": "<domain/>", "disk_path": "/var/lib/hotdish/host/disks/app1.qcow2", "format": "qcow2", "bytes": 100, "virtual_bytes": 200}))
    source.files.should be_empty
    source.layered?.should be_false
    source.all_files.map { |file| {file.name, file.bytes, file.top} }.should eq([{"app1.qcow2", 100_i64, true}])
    Hotdish::HostTypes::MoveTransfer.from_json(%({"address": "a", "bytes": 1, "sha256": "x", "seconds": 1.0})).files.should be_empty
  end

  it "says the agent can copy extra disks and snapshots" do
    Hotdish::Remote::Protocol::AGENT_FEATURES.should contain(Hotdish::HostTypes::MOVE_DISKS_FEATURE)
  end

  it "keeps keys out of logs and the stored command history" do
    move_keys.inspect.should_not contain("secret key pem")
    move_keys.to_s.should_not contain("cert pem")
    Hotdish::Remote::Protocol::UNSTORED.should contain("move_info")
    Hotdish::Remote::Protocol::LONG.should contain("move_receive")
    Hotdish::Remote::Protocol::LONG.should contain("move_send")
  end
end
