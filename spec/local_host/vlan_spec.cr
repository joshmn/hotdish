require "../spec_helper"
require "./support/harness"
require "../../src/hotdish/fake_host"

describe "Hotdish::LocalHost vlans" do
  it "asks the helper for the vlan bridge and returns its name" do
    harness = SpecSupport::Harness.new
    harness.runner.on("sudo", "-n", Hotdish::Paths.helper, "vlan-bridge", "br0", "120", stdout: "hdbr120\n")
    harness.host.ensure_vlan_bridge("br0", 120).should eq("hdbr120")
    call = harness.runner.calls.find!(&.args.includes?("vlan-bridge"))
    call.command.should eq("sudo")
    call.args.should eq(["-n", Hotdish::Paths.helper, "vlan-bridge", "br0", "120"])
  end

  it "passes the helper's reason along without its prefix" do
    harness = SpecSupport::Harness.new
    harness.runner.on("sudo", "-n", Hotdish::Paths.helper, "vlan-bridge", stderr: "Running as unit run-u1.service\nhotdish-helper: eno1 isn't configured by name in netplan, so hotdish can't add vlan 120 to it. add it by hand\n", exit_code: 2)
    error = expect_raises(Hotdish::Host::Error) { harness.host.ensure_vlan_bridge("br0", 120) }
    error.message.should eq("eno1 isn't configured by name in netplan, so hotdish can't add vlan 120 to it. add it by hand")
  end

  it "refuses a bridge name the helper didn't vouch for" do
    harness = SpecSupport::Harness.new
    harness.runner.on("sudo", "-n", Hotdish::Paths.helper, "vlan-bridge", stdout: "br0\n")
    expect_raises(Hotdish::Host::Error, /didn't say which bridge/) { harness.host.ensure_vlan_bridge("br0", 120) }
  end

  it "checks its arguments before calling the helper" do
    harness = SpecSupport::Harness.new
    expect_raises(Hotdish::Host::Error, /out of range/) { harness.host.ensure_vlan_bridge("br0", 0) }
    expect_raises(Hotdish::Host::Error, /out of range/) { harness.host.ensure_vlan_bridge("br0", 4095) }
    ["", "br0 eth0", "../br0", "a-very-long-bridge-name"].each do |bad|
      expect_raises(Hotdish::Host::Error, /isn't a valid bridge name/) { harness.host.ensure_vlan_bridge(bad, 10) }
    end
    harness.runner.calls.should be_empty
  end

  it "asks the helper to remove a vlan bridge" do
    harness = SpecSupport::Harness.new
    harness.runner.on("sudo", "-n", Hotdish::Paths.helper, "vlan-bridge-remove", "120", stderr: "vlan 120 is gone from this host\n")
    harness.host.remove_vlan_bridge(120)
    call = harness.runner.calls.find!(&.args.includes?("vlan-bridge-remove"))
    call.command.should eq("sudo")
    call.args.should eq(["-n", Hotdish::Paths.helper, "vlan-bridge-remove", "120"])
  end

  it "passes the helper's reason for keeping a vlan along" do
    harness = SpecSupport::Harness.new
    harness.runner.on("sudo", "-n", Hotdish::Paths.helper, "vlan-bridge-remove", stderr: "Running as unit run-u2.service\nhotdish-helper: hdbr120 still has vnet3 plugged in, so vlan 120 stays. move or delete those VMs first\n", exit_code: 2)
    error = expect_raises(Hotdish::Host::Error) { harness.host.remove_vlan_bridge(120) }
    error.message.should eq("hdbr120 still has vnet3 plugged in, so vlan 120 stays. move or delete those VMs first")
  end

  it "says something when the helper fails quietly" do
    harness = SpecSupport::Harness.new
    harness.runner.on("sudo", "-n", Hotdish::Paths.helper, "vlan-bridge-remove", exit_code: 1)
    expect_raises(Hotdish::Host::Error, "couldn't remove VLAN 120") { harness.host.remove_vlan_bridge(120) }
  end

  it "checks the vlan before asking the helper to remove it" do
    harness = SpecSupport::Harness.new
    expect_raises(Hotdish::Host::Error, /out of range/) { harness.host.remove_vlan_bridge(0) }
    expect_raises(Hotdish::Host::Error, /out of range/) { harness.host.remove_vlan_bridge(4095) }
    harness.runner.calls.should be_empty
  end
end

describe "Hotdish::FakeHost vlans" do
  it "hands out a bridge per vlan" do
    host = Hotdish::FakeHost.new(1_i64, "fake", 0.0)
    host.ensure_vlan_bridge("br0", 7).should eq("hdbr7")
    host.vlan_bridges.should eq({7 => "hdbr7"})
    expect_raises(Hotdish::Host::Error) { host.ensure_vlan_bridge("br0", 5000) }
  end

  it "drops a vlan bridge and doesn't mind doing it twice" do
    host = Hotdish::FakeHost.new(1_i64, "fake", 0.0)
    host.ensure_vlan_bridge("br0", 7)
    host.ensure_vlan_bridge("br0", 8)
    host.remove_vlan_bridge(7)
    host.remove_vlan_bridge(7)
    host.vlan_bridges.should eq({8 => "hdbr8"})
    expect_raises(Hotdish::Host::Error) { host.remove_vlan_bridge(0) }
  end
end
