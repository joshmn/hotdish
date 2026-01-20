require "../spec_helper"
require "../../src/hotdish/fake_host/fake_host"
require "../local_host/support/builders"

describe "Hotdish::FakeHost firewalls" do
  it "records the rules, keeps the filter addresses and turns off with nil" do
    host = Hotdish::FakeHost.new(1_i64, "fake", 0.0, 7)
    host.set_ip_filter("web01", "52:54:00:11:00:01", ["10.77.0.99"])
    rules = [Hotdish::HostTypes::FirewallRule.new("tcp", 443), Hotdish::HostTypes::FirewallRule.new("tcp", 443)]
    host.set_firewall("web01", "52:54:00:11:00:01", ["10.77.0.50"], rules)
    host.firewall_rules("web01").should eq([Hotdish::HostTypes::FirewallRule.new("tcp", 443)])
    host.filter_addresses("web01").should eq(["10.77.0.99"])
    host.set_firewall("web01", "52:54:00:11:00:01", ["10.77.0.99"], nil)
    host.firewall_rules("web01").should be_nil
    expect_raises(Hotdish::Host::Error) { host.set_firewall("web01", "52:54:00:ff:ff:ff", ["10.77.0.99"], nil) }
  end

  it "applies the firewall while provisioning" do
    host = Hotdish::FakeHost.new(1_i64, "fake", 0.0, 7)
    spec = SpecSupport::Builders.spec("fw01").copy_with(firewall_rules: [Hotdish::HostTypes::FirewallRule.new("tcp", 22)])
    host.provision(spec, Hotdish::Jobs::MemoryReporter.new)
    host.firewall_rules("fw01").should eq([Hotdish::HostTypes::FirewallRule.new("tcp", 22)])
  end
end
