require "../spec_helper"
require "../../src/hotdish/cli/size"
require "../../src/hotdish/web/helpers"
require "../../src/hotdish/backups/backups"
require "../../src/hotdish/vms/move"
require "../../src/hotdish/monitoring/monitoring"

private class DisplaySpec
  include Hotdish::Web::Helpers
end

describe "size and time labels" do
  it "keeps each caller's units, rounding and trailing zeroes" do
    display = DisplaySpec.new
    display.bytes(nil).should eq "-"
    display.bytes(1023).should eq "1023 B"
    display.bytes(1024).should eq "1 KB"
    display.bytes(1_i64 << 50).should eq "1 PB"
    Hotdish::Monitoring.bytes_text(1024_i64).should eq "1 KB"
    Hotdish::VMs::Move.human_bytes(1024).should eq "1.0 KB"
    Hotdish::Backups.human_bytes(1024).should eq "1.0 KiB"
    Hotdish::CLI::Size.format_bytes(11_776).should eq "11.5 KB"
    display.bytes(11_776).should eq "12 KB"
  end

  it "keeps the different minute and hour labels in alerts, the CLI and the panel" do
    display = DisplaySpec.new
    display.duration(nil).should eq "-"
    display.duration(60).should eq "1 min"
    display.duration(61).should eq "1 min 1 s"
    display.duration(3600).should eq "1 h"
    Hotdish::Monitoring.span_text(61).should eq "1m"
    Hotdish::Monitoring.span_text(3660).should eq "1h 1m"
    Hotdish::CLI::Size.format_duration(60).should eq "1m0s"
    Hotdish::CLI::Size.format_duration(3600).should eq "1h0m"
  end
end
