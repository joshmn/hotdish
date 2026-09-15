require "./rigs"

private def rescue_spec : Hotdish::HostTypes::RescueSpec
  image = Hotdish::HostTypes::ImageSpec.new("ubuntu-24.04", "/var/lib/hotdish/host/images/noble.img", "ubuntu24.04", "ubuntu", "amd64", "ubuntu", "qemu-guest-agent")
  Hotdish::HostTypes::RescueSpec.new("ubuntu", "abcd-efgh-jkmn-pqrs", ["ssh-ed25519 AAAAkey laptop"], image, nil, "kvm")
end

describe "rescue over the agent connection" do
  it "runs enter, boot and leave on the agent and brings back the saved settings" do
    rig = LoopRig.new
    rig.start
    rig.settle
    reporter = Hotdish::Jobs::MemoryReporter.new
    rig.remote.rescue_enter("web01", rescue_spec, reporter).should eq("<domain><name>web01</name></domain>")
    rig.remote.rescue_boot("web01", rescue_spec, reporter)
    rig.remote.rescue_leave("web01", "<domain/>", true, reporter)
    calls = rig.agent.host.calls
    calls.should contain("rescue_enter web01 ubuntu ubuntu-24.04")
    calls.should contain("rescue_boot web01")
    calls.should contain("rescue_leave web01 with true")
    SpecSupport.eventually { reporter.lines.includes?("the rescue system is up") }
  end

  it "passes the agent's reason through and tells you to update an old agent" do
    rig = LoopRig.new
    rig.start
    rig.settle
    host = rig.agent.host.as(SpecSupport::TestHost)
    host.rescue_error = "the rescue system boots from the ubuntu-24.04 image, and that image isn't on rack yet"
    expect_raises(Hotdish::Host::Error, /isn't on rack yet/) { rig.remote.rescue_enter("web01", rescue_spec, Hotdish::Jobs::MemoryReporter.new) }
    host.rescue_error = "unknown method rescue_enter"
    expect_raises(Hotdish::Host::Error, "update rack first, its agent is too old for rescue mode") do
      rig.remote.rescue_enter("web01", rescue_spec, Hotdish::Jobs::MemoryReporter.new)
    end
  end

  it "treats the rescue calls as long, stored jobs" do
    {"rescue_enter", "rescue_boot", "rescue_leave"}.each do |method|
      Hotdish::Remote::Protocol.long?(method).should be_true
      Hotdish::Remote::Protocol.idempotent_store?(method).should be_true
    end
  end
end
