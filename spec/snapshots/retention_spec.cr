require "../spec_helper"
require "../../src/hotdish/snapshots/retention"

private alias Item = Hotdish::Snapshots::Retention::Item

private NOW = 1_796_300_000_i64
private GB  = 1024_i64 * 1024 * 1024

private def item(name : String, hours_ago : Int32, automatic : Bool = true, gb : Int64 = 0_i64) : Item
  Item.new(name, NOW - hours_ago.to_i64 * 3600, gb * GB, automatic)
end

private def plan(items : Array(Item), keep : Int32 = 3, age : Time::Span? = nil, limit_gb : Int64? = nil) : Hotdish::Snapshots::Retention::Plan
  Hotdish::Snapshots::Retention.plan(items, keep, age, limit_gb.try { |value| value * GB }, NOW)
end

private def deleted(result : Hotdish::Snapshots::Retention::Plan) : Array({String, String})
  result.deletions.map { |deletion| {deletion.item.name, deletion.reason} }
end

describe Hotdish::Snapshots::Retention do
  it "deletes the oldest automatic snapshots beyond the number to keep, oldest first" do
    items = [item("a", 50), item("b", 40), item("c", 30), item("d", 20), item("e", 10)]
    deleted(plan(items, keep: 3)).should eq([{"a", "keep"}, {"b", "keep"}])
  end

  it "orders by when they were taken, not by the order they came in" do
    items = [item("e", 10), item("a", 50), item("c", 30), item("b", 40)]
    deleted(plan(items, keep: 2)).should eq([{"a", "keep"}, {"b", "keep"}])
  end

  it "never deletes a snapshot taken by hand, however old or many" do
    items = [item("m1", 900, false), item("m2", 800, false), item("a", 30), item("m3", 20, false), item("b", 10)]
    result = plan(items, keep: 1, age: 1.day)
    deleted(result).should eq([{"a", "keep"}])
    result.left.map(&.name).should eq(["m1", "m2", "m3", "b"])
  end

  it "deletes automatic snapshots older than the age limit even when under the count" do
    items = [item("a", 200), item("b", 100), item("c", 10)]
    deleted(plan(items, keep: 5, age: 7.days)).should eq([{"a", "age"}])
    deleted(plan(items, keep: 5, age: nil)).should be_empty
  end

  it "deletes the oldest automatic ones while the space is over the limit" do
    items = [item("a", 30, gb: 4), item("b", 20, gb: 3), item("c", 10, gb: 2)]
    result = plan(items, keep: 5, limit_gb: 4)
    deleted(result).should eq([{"a", "space"}, {"b", "space"}])
    result.total_bytes.should eq(2_i64 * GB)
    result.over?.should be_false
  end

  it "counts a deleted newer snapshot's space against the one below it, since its data merges down" do
    items = [item("a", 30, gb: 1), item("b", 20, gb: 5), item("c", 10, gb: 1)]
    result = plan(items, keep: 2, limit_gb: 100)
    deleted(result).should eq([{"a", "keep"}])
    result.total_bytes.should eq(6_i64 * GB)
    middle = plan([item("m", 40, false, 1), item("a", 30, gb: 5), item("b", 20, gb: 1)], keep: 1)
    deleted(middle).should eq([{"a", "keep"}])
    middle.left.map { |left| {left.name, left.bytes // GB} }.should eq([{"m", 6}, {"b", 1}])
  end

  it "stops at a manual snapshot at the bottom and says manual ones are in the way" do
    items = [item("m", 40, false, 8), item("a", 30, gb: 1), item("b", 20, gb: 1)]
    result = plan(items, keep: 5, limit_gb: 4)
    deleted(result).should be_empty
    result.over?.should be_true
    result.manual_blocking?.should be_true
    result.manual_bytes.should eq(8_i64 * GB)
  end

  it "is over with only manual snapshots and nothing to delete" do
    result = plan([item("m1", 40, false, 3), item("m2", 30, false, 3)], limit_gb: 5)
    result.deletions.should be_empty
    result.over?.should be_true
    result.left.none?(&.automatic).should be_true
  end

  it "has no limit when none is set" do
    result = plan([item("a", 30, gb: 500)], limit_gb: nil)
    result.over?.should be_false
    result.deletions.should be_empty
  end

  it "picks the oldest automatic snapshot to make room only when the vm is full" do
    items = [item("m", 50, false), item("a", 40), item("b", 30), item("c", 20), item("d", 10)]
    Hotdish::Snapshots::Retention.room(items, 5).try(&.name).should eq("a")
    Hotdish::Snapshots::Retention.room(items[0, 4], 5).should be_nil
    manual = (1..5).map { |index| item("m#{index}", index, false) }
    Hotdish::Snapshots::Retention.room(manual, 5).should be_nil
  end
end
