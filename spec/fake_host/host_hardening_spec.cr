require "../spec_helper"
require "../../src/hotdish/fake_host/fake_host"
require "../../src/hotdish/host_hardening"

describe Hotdish::HostHardening do
  it "applies, waits, then confirms so the hardening stays" do
    Hotdish::HostHardening.settle = 0.seconds
    host = Hotdish::FakeHost.new(41_i64, "edge")
    Hotdish::Hosts.register(host)
    reporter = Hotdish::Jobs::MemoryReporter.new
    Hotdish::HostHardening.run_harden(41_i64, "edge", reporter)
    reporter.lines.should contain("apply done")
    reporter.lines.should contain("confirm done")
  ensure
    Hotdish::Hosts.unregister(41_i64)
  end

  it "gives up with a plain message when the host never answers, leaving the automatic undo to run" do
    Hotdish::HostHardening.settle = 0.seconds
    Hotdish::HostHardening.confirm_window = 0.seconds
    reporter = Hotdish::Jobs::MemoryReporter.new
    expect_raises(Hotdish::Host::Error, /isn't connected/) do
      Hotdish::HostHardening.run_harden(42_i64, "gone", reporter)
    end
  end
end

describe "fake host hardening choices" do
  it "reports turned off items and keeps the choices it applied" do
    host = Hotdish::FakeHost.new(43_i64, "fake")
    choices = Hotdish::HostHardening::Choices.new(firewall: "off", logs: false)
    host.hardening(choices).find { |check| check.key == "firewall" }.not_nil!.fix.should eq("off")
    host.harden_apply(choices).should eq("apply done")
    host.applied_choices.should eq(choices)
    expect_raises(Hotdish::Host::Error, /add at least one address/) { host.harden_apply(Hotdish::HostHardening::Choices.new(ssh_listen: "allowlist")) }
  end
end
