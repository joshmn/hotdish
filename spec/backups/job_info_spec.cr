require "../spec_helper"
require "../../src/hotdish/backups/job_info"

describe Hotdish::Backups::JobInfo do
  it "parses an active backup job" do
    info = Hotdish::Backups::JobInfo.parse(SpecSupport.fixture("backups/domjobinfo_active.txt"))
    info.job_type.should eq("Unbounded")
    info.active?.should be_true
    info.operation.should eq("Backup")
    info.elapsed_ms.should eq(8341)
    info.processed.should eq((2.311 * 1024 ** 3).round.to_i64)
    info.total.should eq(20_i64 * 1024 ** 3)
    info.remaining.should eq((17.689 * 1024 ** 3).round.to_i64)
    info.percent.should eq(11.6)
  end

  it "parses a completed job" do
    info = Hotdish::Backups::JobInfo.parse(SpecSupport.fixture("backups/domjobinfo_completed.txt"))
    info.completed?.should be_true
    info.active?.should be_false
    info.remaining.should eq(0)
    info.percent.should eq(100.0)
  end

  it "parses a failed job" do
    info = Hotdish::Backups::JobInfo.parse(SpecSupport.fixture("backups/domjobinfo_failed.txt"))
    info.failed?.should be_true
    info.processed.should eq(512_i64 * 1024 ** 2)
  end

  it "parses no job" do
    info = Hotdish::Backups::JobInfo.parse(SpecSupport.fixture("backups/domjobinfo_none.txt"))
    info.none?.should be_true
    info.total.should be_nil
    info.percent.should be_nil
  end

  it "falls back to file counters" do
    info = Hotdish::Backups::JobInfo.parse(SpecSupport.fixture("backups/domjobinfo_file_fields.txt"))
    info.processed.should eq(64_i64 * 1024)
    info.total.should eq(1024_i64 ** 3)
  end

  it "treats empty output as no job" do
    Hotdish::Backups::JobInfo.parse("").none?.should be_true
  end

  it "parses sizes with units" do
    parse = ->(text : String) { Hotdish::Backups::JobInfo.parse_size(text) }
    parse.call("0.000 B").should eq(0)
    parse.call("512 B").should eq(512)
    parse.call("1.000 KiB").should eq(1024)
    parse.call("1.5 MiB").should eq(1572864)
    parse.call("2.000 TiB").should eq(2_i64 * 1024_i64 ** 4)
    parse.call("garbage").should be_nil
  end
end
