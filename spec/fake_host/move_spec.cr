require "../spec_helper"
require "../../src/hotdish/fake_host/fake_host"

private def lane_keys : Hotdish::HostTypes::MoveKeys
  Hotdish::HostTypes::MoveKeys.new("ca", "cert", "key", "peer")
end

private def network(address : String = "10.0.1.2") : Hotdish::HostTypes::NetworkSpec
  Hotdish::HostTypes::NetworkSpec.new("br0", "52:54:00:11:00:01", address, 28, "10.0.1.1", ["1.1.1.1"], false)
end

private def copy(source : Hotdish::FakeHost, target : Hotdish::FakeHost, name : String, token : String = "t1") : {Hotdish::HostTypes::MoveTransfer, Hotdish::HostTypes::MoveTransfer}
  target.remove_domain(name) if target.domain(name)
  bytes = source.move_source(name).bytes
  landed = Channel(Hotdish::HostTypes::MoveTransfer | Exception).new(1)
  spawn do
    outcome = begin
      target.move_receive(Hotdish::HostTypes::MoveReceive.new(name, "disk", token, lane_keys, 8042, 2, bytes), Hotdish::Jobs::MemoryReporter.new)
    rescue error
      error
    end
    landed.send(outcome)
  end
  sent = source.move_send(Hotdish::HostTypes::MoveSend.new(name, "disk", token, lane_keys, ["100.64.0.3"], 8042, "/disk", 1, 2), Hotdish::Jobs::MemoryReporter.new)
  {sent, landed.receive.as(Hotdish::HostTypes::MoveTransfer)}
end

describe "FakeHost moves" do
  it "copies a stopped vm into another fake host and sets it up there" do
    source = Hotdish::FakeHost.new(1_i64, "local", 0.0, 1)
    target = Hotdish::FakeHost.new(2_i64, "rack", 0.0, 2)
    source.power("web01", Hotdish::HostTypes::PowerAction::ForceOff)
    sent, received = copy(source, target, "web01")
    sent.sha256.should eq(received.sha256)
    target.staged?("web01").should be_true
    info = source.move_source("web01")
    uuid = target.move_place(Hotdish::HostTypes::MovePlace.new("web01", info.xml, network, "network: {}", 2, 2048_i64, "6f1c1a52-1111-4222-8333-444455556666", info.bytes, info.virtual_bytes))
    uuid.should eq("6f1c1a52-1111-4222-8333-444455556666")
    target.domain("web01").not_nil!.state.should eq(Hotdish::HostTypes::DomainState::ShutOff)
    target.filter_addresses("web01").should eq(["10.0.1.2"])
    target.file("web01", "/etc/netplan/50-hotdish.yaml").not_nil![0].should eq("network: {}")
  end

  it "won't copy a running vm" do
    source = Hotdish::FakeHost.new(1_i64, "local", 0.0, 1)
    target = Hotdish::FakeHost.new(2_i64, "rack", 0.0, 2)
    expect_raises(Hotdish::Host::Error, /still running/) { copy(source, target, "web01", "t2") }
  end

  it "discards a staged copy and a placed domain" do
    source = Hotdish::FakeHost.new(1_i64, "local", 0.0, 1)
    target = Hotdish::FakeHost.new(2_i64, "rack", 0.0, 2)
    source.power("web01", Hotdish::HostTypes::PowerAction::ForceOff)
    copy(source, target, "web01", "t3")
    target.move_discard("web01", false)
    target.staged?("web01").should be_false
    target.discarded.should eq([{"web01", false}])
  end

  it "acts like an old agent when told to" do
    host = Hotdish::FakeHost.new(1_i64, "local", 0.0, 1)
    host.move_ready = false
    expect_raises(Hotdish::Host::Error, /update local to/) { host.move_info }
  end
end
