require "../spec_helper"
require "../../src/hotdish/snapshots/due"

private ZONE = Time::Location.fixed("minus6", -6 * 3600)

private def at(y : Int32, m : Int32, d : Int32, h : Int32, min : Int32 = 0) : Time
  Time.local(y, m, d, h, min, 0, location: ZONE)
end

private def schedule(frequency : String = "daily", hour : Int32 = 2, minute : Int32 = 0, weekday : Int32 = 0) : Hotdish::Snapshots::Schedule
  Hotdish::Snapshots::Schedule.new(frequency, hour, minute, weekday, true, 3, 7, 0)
end

private def run(slot : Time, started : Time, status : String = "succeeded", final : Bool = false) : Hotdish::Snapshots::Due::Run
  Hotdish::Snapshots::Due::Run.new(slot.to_unix, started.to_unix, status, final)
end

private def due : Hotdish::Snapshots::Due.class
  Hotdish::Snapshots::Due
end

describe Hotdish::Snapshots::Due do
  describe "slots" do
    it "has no slot when off" do
      due.latest_slot(schedule("off"), at(2026, 12, 3, 10)).should be_nil
      due.next_slot(schedule("off"), at(2026, 12, 3, 10)).should be_nil
      due.due?(schedule("off"), at(2026, 12, 3, 10), [] of Hotdish::Snapshots::Due::Run).should be_false
    end

    it "finds hourly slots at the minute past each hour" do
      hourly = schedule("hourly", minute: 15)
      due.latest_slot(hourly, at(2026, 12, 3, 10, 20)).should eq(at(2026, 12, 3, 10, 15))
      due.latest_slot(hourly, at(2026, 12, 3, 10, 15)).should eq(at(2026, 12, 3, 10, 15))
      due.latest_slot(hourly, at(2026, 12, 3, 10, 14)).should eq(at(2026, 12, 3, 9, 15))
      due.latest_slot(hourly, at(2026, 12, 3, 0, 5)).should eq(at(2026, 12, 2, 23, 15))
      due.next_slot(hourly, at(2026, 12, 3, 10, 20)).should eq(at(2026, 12, 3, 11, 15))
    end

    it "finds daily slots at the hour and minute" do
      daily = schedule("daily", 2, 30)
      due.latest_slot(daily, at(2026, 12, 3, 10)).should eq(at(2026, 12, 3, 2, 30))
      due.latest_slot(daily, at(2026, 12, 3, 2, 29)).should eq(at(2026, 12, 2, 2, 30))
      due.next_slot(daily, at(2026, 12, 3, 10)).should eq(at(2026, 12, 4, 2, 30))
      due.next_slot(daily, at(2026, 12, 31, 10)).should eq(at(2027, 1, 1, 2, 30))
    end

    it "finds weekly slots on the weekday (0 is sunday)" do
      sunday = schedule("weekly", 4, 0, 0)
      due.latest_slot(sunday, at(2026, 12, 3, 10)).should eq(at(2026, 11, 29, 4))
      due.latest_slot(sunday, at(2026, 11, 29, 3, 59)).should eq(at(2026, 11, 22, 4))
      due.next_slot(sunday, at(2026, 12, 3, 10)).should eq(at(2026, 12, 6, 4))
      thursday = schedule("weekly", 2, 0, 4)
      due.latest_slot(thursday, at(2026, 12, 3, 2)).should eq(at(2026, 12, 3, 2))
    end

    it "keeps the wall clock time for daily slots across a dst change, the way backups do" do
      begin
        zone = Time::Location.load("America/Chicago")
      rescue
        pending!("tzdata isn't available")
      end
      before = Time.local(2026, 3, 7, 12, 0, 0, location: zone)
      daily = schedule("daily", 2, 30)
      due.next_slot(daily, before).not_nil!.day.should eq(8)
      after = Time.local(2026, 3, 9, 12, 0, 0, location: zone)
      slot = due.latest_slot(daily, after).not_nil!
      {slot.hour, slot.minute}.should eq({2, 30})
      due.next_slot(daily, after).not_nil!.hour.should eq(2)
      fall = Time.local(2026, 11, 2, 12, 0, 0, location: zone)
      due.latest_slot(daily, fall).not_nil!.hour.should eq(2)
    end

    it "keeps hourly slots an hour apart in real time across a dst change" do
      begin
        zone = Time::Location.load("America/Chicago")
      rescue
        pending!("tzdata isn't available")
      end
      hourly = schedule("hourly", minute: 30)
      spring = Time.local(2026, 3, 8, 3, 40, 0, location: zone)
      latest = due.latest_slot(hourly, spring).not_nil!
      latest.minute.should eq(30)
      (spring - latest).should eq(10.minutes)
      (due.next_slot(hourly, spring).not_nil! - latest).should eq(1.hour)
      fall = Time.local(2026, 11, 1, 1, 40, 0, location: zone)
      slot = due.latest_slot(hourly, fall).not_nil!
      (fall - slot).should eq(10.minutes)
    end

    it "works in zones with a half hour offset" do
      india = Time::Location.fixed("plus530", 5 * 3600 + 1800)
      now = Time.local(2026, 12, 3, 10, 20, 0, location: india)
      slot = due.latest_slot(schedule("hourly", minute: 15), now).not_nil!
      {slot.hour, slot.minute}.should eq({10, 15})
    end
  end

  describe "due?" do
    it "is due right after the slot when nothing ran" do
      due.due?(schedule, at(2026, 12, 3, 2, 1), [] of Hotdish::Snapshots::Due::Run).should be_true
    end

    it "waits for the next slot when the last one passed too long ago" do
      due.due?(schedule, at(2026, 12, 3, 4, 59), [] of Hotdish::Snapshots::Due::Run).should be_true
      due.due?(schedule, at(2026, 12, 3, 5, 0), [] of Hotdish::Snapshots::Due::Run).should be_false
      due.due?(schedule("hourly"), at(2026, 12, 3, 10, 59), [] of Hotdish::Snapshots::Due::Run).should be_true
    end

    it "isn't due once a run succeeded or is still running in the slot" do
      slot = at(2026, 12, 3, 2)
      ["succeeded", "running"].each do |status|
        due.due?(schedule, at(2026, 12, 3, 3), [run(slot, slot + 1.minute, status)]).should be_false
      end
    end

    it "retries a failed run after ten minutes, at most three times" do
      slot = at(2026, 12, 3, 2)
      once = [run(slot, slot, "failed")]
      due.due?(schedule, slot + 9.minutes, once).should be_false
      due.due?(schedule, slot + 10.minutes, once).should be_true
      thrice = [run(slot, slot, "failed"), run(slot, slot + 10.minutes, "failed"), run(slot, slot + 20.minutes, "failed")]
      due.due?(schedule, slot + 2.hours, thrice).should be_false
    end

    it "tries again after a skip that can clear up, but not after one that can't" do
      slot = at(2026, 12, 3, 2)
      due.due?(schedule, slot + 11.minutes, [run(slot, slot, "skipped", false)]).should be_true
      due.due?(schedule, slot + 5.minutes, [run(slot, slot, "skipped", false)]).should be_false
      due.due?(schedule, slot + 2.hours, [run(slot, slot, "skipped", true)]).should be_false
    end

    it "ignores runs from other slots" do
      due.due?(schedule, at(2026, 12, 3, 2, 5), [run(at(2026, 12, 2, 2), at(2026, 12, 2, 2))]).should be_true
    end
  end
end
