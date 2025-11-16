require "../spec_helper"
require "../../src/hotdish/fake_host/fake_host"

describe "fake host tailscale ssh" do
  it "turns tailscale ssh on and off" do
    host = Hotdish::FakeHost.new(7_i64, "fake")
    host.tailscale_ssh.should eq("off")
    host.set_tailscale_ssh(true).should eq("on")
    host.set_tailscale_ssh(false).should eq("off")
  end
end
