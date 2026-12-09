require "../spec_helper"
require "../../src/hotdish/backups/retention"

private UTC = Time::Location::UTC

private def entries(*stamps : String) : Array(Hotdish::Backups::Retention::Entry)
  stamps.map_with_index do |stamp, index|
    Hotdish::Backups::Retention::Entry.new(index.to_i64 + 1, Time.parse_utc(stamp, "%Y-%m-%d %H:%M"))
  end.to_a
end

private def daily_run(from : String, days : Int32) : Array(Hotdish::Backups::Retention::Entry)
  start = Time.parse_utc(from, "%Y-%m-%d")
  (0...days).map { |day| Hotdish::Backups::Retention::Entry.new(day.to_i64 + 1, start + day.days + 3.hours) }
end

describe Hotdish::Backups::Retention do
  it "keeps nothing and prunes nothing for no backups" do
    Hotdish::Backups::Retention.keep([] of Hotdish::Backups::Retention::Entry, 7, 4, UTC).should be_empty
    Hotdish::Backups::Retention.prune([] of Hotdish::Backups::Retention::Entry, 7, 4, UTC).should be_empty
  end

  it "never deletes the newest backup" do
    list = entries("2026-01-01 03:00", "2026-01-02 03:00", "2026-01-03 03:00")
    Hotdish::Backups::Retention.prune(list, 0, 0, UTC).should eq([1_i64, 2_i64])
    Hotdish::Backups::Retention.keep(list, 0, 0, UTC).should eq(Set{3_i64})
  end

  it "keeps the newest of each of the last N days and weeks over two months of dailies" do
    list = daily_run("2026-10-01", 62)
    kept = Hotdish::Backups::Retention.keep(list, 7, 4, UTC)
    by_day = ->(id : Int64) { list.find { |entry| entry.id == id }.not_nil!.at.to_s("%m-%d") }
    kept.map { |id| by_day.call(id) }.sort.should eq(["11-15", "11-22", "11-25", "11-26", "11-27", "11-28", "11-29", "11-30", "12-01"])
    Hotdish::Backups::Retention.prune(list, 7, 4, UTC).size.should eq(62 - 9)
  end

  it "keeps only the newest of a day when there are several" do
    list = entries("2026-03-01 01:00", "2026-03-01 09:00", "2026-03-01 23:00", "2026-03-02 02:00", "2026-03-02 05:00")
    Hotdish::Backups::Retention.keep(list, 2, 0, UTC).should eq(Set{3_i64, 5_i64})
    Hotdish::Backups::Retention.prune(list, 2, 0, UTC).should eq([1_i64, 2_i64, 4_i64])
  end

  it "counts days that have backups, not calendar days" do
    list = entries("2026-03-01 03:00", "2026-03-05 03:00", "2026-03-20 03:00", "2026-04-02 03:00")
    Hotdish::Backups::Retention.keep(list, 3, 0, UTC).should eq(Set{2_i64, 3_i64, 4_i64})
  end

  it "keeps weeklies by iso week across a year boundary" do
    list = entries("2026-12-24 03:00", "2026-12-28 03:00", "2026-12-31 03:00", "2027-01-01 03:00", "2027-01-03 03:00", "2027-01-04 03:00", "2027-01-08 03:00")
    kept = Hotdish::Backups::Retention.keep(list, 1, 3, UTC)
    kept.should eq(Set{7_i64, 5_i64, 1_i64})
  end

  it "keeps weekly picks beyond the daily window" do
    list = daily_run("2026-01-01", 40)
    kept = Hotdish::Backups::Retention.keep(list, 3, 3, UTC)
    kept.size.should eq(4)
    kept.includes?(32_i64).should be_true
    kept.includes?(40_i64).should be_true
    kept.includes?(39_i64).should be_true
    kept.includes?(38_i64).should be_true
  end

  it "treats day boundaries in the given location" do
    zone = Time::Location.fixed("minus6", -6 * 3600)
    list = entries("2026-05-02 01:00", "2026-05-02 20:00")
    Hotdish::Backups::Retention.keep(list, 2, 0, UTC).should eq(Set{2_i64})
    Hotdish::Backups::Retention.keep(list, 2, 0, zone).should eq(Set{1_i64, 2_i64})
  end

  it "breaks ties between identical timestamps by id" do
    list = [Hotdish::Backups::Retention::Entry.new(1_i64, Time.utc(2026, 1, 1)), Hotdish::Backups::Retention::Entry.new(2_i64, Time.utc(2026, 1, 1))]
    Hotdish::Backups::Retention.keep(list, 1, 0, UTC).should eq(Set{2_i64})
  end

  it "is stable when entries arrive in any order" do
    list = daily_run("2026-02-01", 30)
    expected = Hotdish::Backups::Retention.keep(list, 7, 4, UTC)
    Hotdish::Backups::Retention.keep(list.reverse, 7, 4, UTC).should eq(expected)
    Hotdish::Backups::Retention.keep(list.shuffle, 7, 4, UTC).should eq(expected)
  end
end

describe "Hotdish::Backups::Retention.buckets" do
  it "returns nothing for no backups" do
    Hotdish::Backups::Retention.buckets([] of Hotdish::Backups::Retention::Entry, 7, 4, UTC).should be_empty
  end

  it "names the buckets that kept each backup and leaves out the ones nothing kept" do
    list = entries("2026-03-01 01:00", "2026-03-01 09:00", "2026-03-02 02:00", "2026-03-02 05:00")
    found = Hotdish::Backups::Retention.buckets(list, 2, 0, UTC)
    found.should eq({4_i64 => ["newest", "daily"], 2_i64 => ["daily"]})
    found.has_key?(1_i64).should be_false
    found.has_key?(3_i64).should be_false
  end

  it "labels a backup kept by several buckets with each of them, in order" do
    list = daily_run("2026-10-01", 62)
    found = Hotdish::Backups::Retention.buckets(list, 7, 4, UTC, 2)
    found[list.last.id].should eq(["newest", "daily", "weekly", "monthly"])
  end

  it "keeps exactly the ids that keep keeps" do
    list = daily_run("2026-10-01", 62)
    Hotdish::Backups::Retention.buckets(list, 7, 4, UTC, 3).keys.to_set.should eq(Hotdish::Backups::Retention.keep(list, 7, 4, UTC, 3))
    Hotdish::Backups::Retention.buckets(list.shuffle, 0, 0, UTC).keys.should eq([62_i64])
  end

  it "marks weekly picks that fall outside the daily window" do
    list = daily_run("2026-01-01", 40)
    found = Hotdish::Backups::Retention.buckets(list, 3, 3, UTC)
    found[32_i64].should eq(["weekly"])
    found[39_i64].should contain("daily")
    found[40_i64].should eq(["newest", "daily", "weekly"])
  end
end
