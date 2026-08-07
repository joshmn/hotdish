require "../spec_helper"
require "../../src/hotdish/cli/args"

describe "hotdish vm limits" do
  it "reads each limit into the API field name" do
    options = Hotdish::CLI::Args.vm_limits(["web01", "--disk-read", "50", "--disk-write-ops", "500", "--net-in", "100", "--net-in-burst", "10"])
    options.name.should eq("web01")
    options.values.should eq({"disk_read_mbps" => 50_i64, "disk_write_iops" => 500_i64, "net_in_mbit" => 100_i64, "net_in_burst_mb" => 10_i64})
    options.none.should be_false
  end

  it "shows the limits when given no flags and clears them with --none" do
    Hotdish::CLI::Args.vm_limits(["web01"]).values.should be_empty
    Hotdish::CLI::Args.vm_limits(["web01", "--none"]).none.should be_true
  end

  it "refuses a number that isn't one" do
    expect_raises(Hotdish::CLI::UsageError) { Hotdish::CLI::Args.vm_limits(["web01", "--net-out", "fast"]) }
    expect_raises(Hotdish::CLI::UsageError) { Hotdish::CLI::Args.vm_limits([] of String) }
  end
end
