require "../spec_helper"
require "../../src/hotdish/cli/progress_line"

describe Hotdish::CLI::ProgressLine do
  it "renders phase, percent, bar, rate and eta" do
    line = Hotdish::CLI::ProgressLine.render("copy", 42.0, 85_i64 * 1024 * 1024, 70_i64)
    line.should eq("copy   42%  [########            ]  85 MB/s  eta 1m10s")
  end

  it "leaves out rate and eta when unknown" do
    Hotdish::CLI::ProgressLine.render("freeze", 100.0, nil, nil).should eq("freeze  100%  [####################]")
  end

  it "shows dashes without a percent" do
    Hotdish::CLI::ProgressLine.render("boot", nil, nil, nil).should eq("boot   --%  [                    ]")
  end

  it "clamps out of range percents" do
    Hotdish::CLI::ProgressLine.render("x", 250.0, nil, nil).should contain("100%")
    Hotdish::CLI::ProgressLine.render("x", -5.0, nil, nil).should contain("  0%")
  end

  it "builds a line from a progress event" do
    data = JSON.parse(%({"phase":"upload","percent":50.0,"bytes_done":10,"bytes_total":20,"rate":1048576,"eta_seconds":9}))
    Hotdish::CLI::ProgressLine.from_event(data).should eq("upload   50%  [##########          ]  1 MB/s  eta 9s")
  end

  it "ignores events without a phase" do
    Hotdish::CLI::ProgressLine.from_event(JSON.parse(%({"percent":5}))).should be_nil
  end
end
