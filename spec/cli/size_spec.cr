require "../spec_helper"
require "../../src/hotdish/cli/size"

describe Hotdish::CLI::Size do
  it "parses ram in megabytes" do
    Hotdish::CLI::Size.ram_mb("4G").should eq(4096)
    Hotdish::CLI::Size.ram_mb("512M").should eq(512)
    Hotdish::CLI::Size.ram_mb("2048").should eq(2048)
    Hotdish::CLI::Size.ram_mb("1.5g").should eq(1536)
    Hotdish::CLI::Size.ram_mb("4GiB").should eq(4096)
  end

  it "parses disk in whole gigabytes" do
    Hotdish::CLI::Size.disk_gb("40G").should eq(40)
    Hotdish::CLI::Size.disk_gb("40").should eq(40)
    Hotdish::CLI::Size.disk_gb("1t").should eq(1024)
  end

  it "rejects fractional or tiny disks" do
    expect_raises(Hotdish::CLI::UsageError) { Hotdish::CLI::Size.disk_gb("1.5G") }
    expect_raises(Hotdish::CLI::UsageError) { Hotdish::CLI::Size.disk_gb("512M") }
  end

  it "rejects junk" do
    expect_raises(Hotdish::CLI::UsageError) { Hotdish::CLI::Size.ram_mb("lots") }
    expect_raises(Hotdish::CLI::UsageError) { Hotdish::CLI::Size.ram_mb("4x") }
    expect_raises(Hotdish::CLI::UsageError) { Hotdish::CLI::Size.ram_mb("-4G") }
    expect_raises(Hotdish::CLI::UsageError) { Hotdish::CLI::Size.ram_mb("0") }
  end

  it "formats bytes and rates" do
    Hotdish::CLI::Size.format_bytes(512).should eq("512 B")
    Hotdish::CLI::Size.format_bytes(1536).should eq("1.5 KB")
    Hotdish::CLI::Size.format_bytes(85 * 1024 * 1024).should eq("85 MB")
    Hotdish::CLI::Size.format_bytes(3_u64 * 1024 * 1024 * 1024).should eq("3 GB")
    Hotdish::CLI::Size.format_rate(85 * 1024 * 1024).should eq("85 MB/s")
  end

  it "formats durations" do
    Hotdish::CLI::Size.format_duration(45).should eq("45s")
    Hotdish::CLI::Size.format_duration(70).should eq("1m10s")
    Hotdish::CLI::Size.format_duration(3900).should eq("1h5m")
  end
end
