require "../spec_helper"
require "../../src/hotdish/cli/args"

describe "vm create with extra addresses" do
  it "reads the extra address counts and specific addresses" do
    options = Hotdish::CLI::Args.vm_create(["web01", "--extra-ipv4", "2", "--extra-ipv6", "1", "--extra-ip", "10.0.0.9", "--extra-ip", "2001:db8::9"])
    options.extra_ipv4.should eq(2)
    options.extra_ipv6.should eq(1)
    options.extra_addresses.should eq(["10.0.0.9", "2001:db8::9"])
  end

  it "leaves them out when they aren't given" do
    options = Hotdish::CLI::Args.vm_create(["web01"])
    options.extra_ipv4.should be_nil
    options.extra_ipv6.should be_nil
    options.extra_addresses.should be_empty
  end

  it "refuses extras on an ISO install and a count that isn't a number" do
    expect_raises(Hotdish::CLI::UsageError, /don't go with --iso/) { Hotdish::CLI::Args.vm_create(["web01", "--iso", "x.iso", "--extra-ipv4", "1"]) }
    expect_raises(Hotdish::CLI::UsageError) { Hotdish::CLI::Args.vm_create(["web01", "--extra-ipv4", "lots"]) }
  end
end
