require "../spec_helper"
require "../../src/hotdish/fake_host/fake_host"

private def fake_rescue_spec(path : String = "/var/lib/hotdish/host/images/noble.img") : Hotdish::HostTypes::RescueSpec
  image = Hotdish::HostTypes::ImageSpec.new("ubuntu-24.04", path, "ubuntu24.04", "ubuntu", "amd64", "ubuntu", "qemu-guest-agent")
  Hotdish::HostTypes::RescueSpec.new("ubuntu", "abcd-efgh-jkmn-pqrs", ["ssh-ed25519 AAAAkey laptop"], image, nil, "kvm")
end

private def s3_target : Hotdish::HostTypes::S3Target
  Hotdish::HostTypes::S3Target.new("https://s3.example.com", "us-east-1", "bucket", "hotdish", "ak", "sk", false)
end

describe "FakeHost rescue" do
  it "boots a rescue system on a stopped domain and pauses backups and snapshots until it leaves" do
    host = Hotdish::FakeHost.new(1_i64, "fake", 0.0, 7)
    reporter = Hotdish::Jobs::MemoryReporter.new
    expect_raises(Hotdish::Host::Error, /still running/) { host.rescue_enter("web01", fake_rescue_spec, reporter) }
    host.power("web01", Hotdish::HostTypes::PowerAction::ForceOff)
    host.rescue_enter("web01", fake_rescue_spec, reporter).should contain("<name>web01</name>")
    host.rescue?("web01").should be_true
    host.domain("web01").not_nil!.state.should eq(Hotdish::HostTypes::DomainState::Running)
    host.console_log("web01").should contain("web01-rescue login:")
    request = Hotdish::HostTypes::BackupRequest.new("web01", "hotdish/web01/20261201T120000Z-1/", s3_target, "age1x", {} of String => String)
    expect_raises(Hotdish::Host::Error, "web01 is in rescue mode, so backing it up is paused until you leave rescue mode") { host.backup(request, reporter) }
    expect_raises(Hotdish::Host::Error, /taking snapshots is paused/) { host.create_snapshot("web01", "hd-20261201T120000Z", "") }
    host.rescue_leave("web01", nil, true, reporter)
    host.rescue?("web01").should be_false
    host.domain("web01").not_nil!.state.should eq(Hotdish::HostTypes::DomainState::Running)
  end

  it "refuses a missing image" do
    host = Hotdish::FakeHost.new(1_i64, "fake", 0.0, 7)
    expect_raises(Hotdish::Host::Error, /isn't on fake yet/) { host.rescue_enter("build01", fake_rescue_spec(""), Hotdish::Jobs::MemoryReporter.new) }
  end
end
