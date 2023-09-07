require "../spec_helper"
require "../../src/hotdish/backups/store"

private ZONE = Time::Location.fixed("minus6", -6 * 3600)

private def at(y : Int32, m : Int32, d : Int32, h : Int32, min : Int32 = 0) : Time
  Time.local(y, m, d, h, min, 0, location: ZONE)
end

private def schedule(frequency : String = "daily", hour : Int32 = 3, weekday : Int32 = 0) : Hotdish::Backups::Schedule
  Hotdish::Backups::Schedule.new(1_i64, frequency, hour, weekday, 7, 4, 30)
end

private def run(time : Time, status : String = "succeeded", finished : Time? = nil) : Hotdish::Backups::Due::Run
  Hotdish::Backups::Due::Run.new(time.to_unix, (finished || time + 5.minutes).to_unix, status)
end

describe Hotdish::Backups::Due do
  describe "slots" do
    it "finds the latest daily slot" do
      Hotdish::Backups::Due.latest_slot(schedule, at(2026, 12, 1, 10)).should eq(at(2026, 12, 1, 3))
      Hotdish::Backups::Due.latest_slot(schedule, at(2026, 12, 1, 3)).should eq(at(2026, 12, 1, 3))
      Hotdish::Backups::Due.latest_slot(schedule, at(2026, 12, 1, 2, 59)).should eq(at(2026, 11, 30, 3))
    end

    it "finds the latest weekly slot (0 is sunday)" do
      weekly = schedule("weekly", 4, 0)
      Hotdish::Backups::Due.latest_slot(weekly, at(2026, 12, 1, 10)).should eq(at(2026, 11, 29, 4))
      Hotdish::Backups::Due.latest_slot(weekly, at(2026, 11, 29, 3, 59)).should eq(at(2026, 11, 22, 4))
      Hotdish::Backups::Due.latest_slot(weekly, at(2026, 11, 29, 4)).should eq(at(2026, 11, 29, 4))
      tuesday = schedule("weekly", 5, 2)
      Hotdish::Backups::Due.latest_slot(tuesday, at(2026, 12, 1, 4)).should eq(at(2026, 11, 24, 5))
      Hotdish::Backups::Due.latest_slot(tuesday, at(2026, 12, 1, 5)).should eq(at(2026, 12, 1, 5))
    end

    it "has no slot when off" do
      Hotdish::Backups::Due.latest_slot(schedule("off"), at(2026, 12, 1, 10)).should be_nil
      Hotdish::Backups::Due.next_slot(schedule("off"), at(2026, 12, 1, 10)).should be_nil
    end

    it "finds the next slot" do
      Hotdish::Backups::Due.next_slot(schedule, at(2026, 12, 1, 10)).should eq(at(2026, 12, 2, 3))
      Hotdish::Backups::Due.next_slot(schedule, at(2026, 12, 1, 1)).should eq(at(2026, 12, 1, 3))
      Hotdish::Backups::Due.next_slot(schedule("weekly", 4, 0), at(2026, 12, 1, 10)).should eq(at(2026, 12, 6, 4))
    end

    it "crosses month and year ends" do
      Hotdish::Backups::Due.next_slot(schedule, at(2026, 12, 31, 10)).should eq(at(2027, 1, 1, 3))
      Hotdish::Backups::Due.latest_slot(schedule, at(2027, 1, 1, 1)).should eq(at(2026, 12, 31, 3))
    end

    it "keeps the wall clock hour across a dst change" do
      begin
        zone = Time::Location.load("America/Chicago")
      rescue
        pending!("tzdata isn't available")
      end
      now = Time.local(2026, 3, 8, 12, 0, 0, location: zone)
      slot = Hotdish::Backups::Due.latest_slot(schedule, now).not_nil!
      slot.hour.should eq(3)
      Hotdish::Backups::Due.next_slot(schedule, now).not_nil!.hour.should eq(3)
    end
  end

  describe "due?" do
    it "is due when nothing ran in the slot" do
      Hotdish::Backups::Due.due?(schedule, at(2026, 12, 1, 3, 1), [] of Hotdish::Backups::Due::Run).should be_true
      Hotdish::Backups::Due.due?(schedule, at(2026, 12, 1, 3, 1), [run(at(2026, 11, 30, 3))]).should be_true
    end

    it "is not due when a backup ran in the slot, whatever its state" do
      ["succeeded", "running", "cancelled"].each do |status|
        Hotdish::Backups::Due.due?(schedule, at(2026, 12, 1, 9), [run(at(2026, 12, 1, 3, 2), status)]).should be_false
      end
    end

    it "counts manual backups made after the slot" do
      Hotdish::Backups::Due.due?(schedule, at(2026, 12, 1, 9), [run(at(2026, 12, 1, 8))]).should be_false
    end

    it "is never due when off" do
      Hotdish::Backups::Due.due?(schedule("off"), at(2026, 12, 1, 9), [] of Hotdish::Backups::Due::Run).should be_false
    end

    it "retries failures after 30 minutes, up to three attempts" do
      first = run(at(2026, 12, 1, 3), "failed", at(2026, 12, 1, 3, 10))
      Hotdish::Backups::Due.due?(schedule, at(2026, 12, 1, 3, 20), [first]).should be_false
      Hotdish::Backups::Due.due?(schedule, at(2026, 12, 1, 3, 40), [first]).should be_true
      second = run(at(2026, 12, 1, 3, 41), "failed", at(2026, 12, 1, 3, 50))
      third = run(at(2026, 12, 1, 4, 21), "failed", at(2026, 12, 1, 4, 30))
      Hotdish::Backups::Due.due?(schedule, at(2026, 12, 1, 5), [first, second]).should be_true
      Hotdish::Backups::Due.due?(schedule, at(2026, 12, 1, 9), [first, second, third]).should be_false
    end

    it "does not retry when a later attempt succeeded" do
      failed = run(at(2026, 12, 1, 3), "failed", at(2026, 12, 1, 3, 10))
      ok = run(at(2026, 12, 1, 4), "succeeded")
      Hotdish::Backups::Due.due?(schedule, at(2026, 12, 1, 9), [failed, ok]).should be_false
    end

    it "uses the weekly slot" do
      weekly = schedule("weekly", 4, 0)
      Hotdish::Backups::Due.due?(weekly, at(2026, 12, 1, 9), [run(at(2026, 11, 29, 4, 1))]).should be_false
      Hotdish::Backups::Due.due?(weekly, at(2026, 12, 1, 9), [run(at(2026, 11, 22, 4, 1))]).should be_true
    end
  end

  describe "overdue?" do
    it "fires once now minus the last success passes the period plus the threshold" do
      last = at(2026, 12, 1, 3).to_unix
      due = Hotdish::Backups::Due
      due.overdue?(schedule, at(2026, 12, 3, 2, 59), 0_i64, last).should be_false
      due.overdue?(schedule, at(2026, 12, 3, 3), 0_i64, last).should be_false
      due.overdue?(schedule, at(2026, 12, 3, 3, 1), 0_i64, last).should be_true
    end

    it "uses the threshold it is given" do
      last = at(2026, 12, 1, 3).to_unix
      due = Hotdish::Backups::Due
      due.overdue?(schedule, at(2026, 12, 2, 12), 0_i64, last, 6.hours).should be_true
      due.overdue?(schedule, at(2026, 12, 2, 8), 0_i64, last, 6.hours).should be_false
    end

    it "measures from the schedule start when nothing ever succeeded" do
      since = at(2026, 11, 1, 0).to_unix
      Hotdish::Backups::Due.overdue?(schedule, at(2026, 11, 2, 23), since, nil).should be_false
      Hotdish::Backups::Due.overdue?(schedule, at(2026, 11, 3, 1), since, nil).should be_true
    end

    it "ignores the start once a success exists" do
      last = at(2026, 12, 1, 3).to_unix
      Hotdish::Backups::Due.overdue?(schedule, at(2026, 12, 2, 12), at(2026, 1, 1, 0).to_unix, last).should be_false
    end

    it "gives weekly schedules a week plus the threshold" do
      weekly = schedule("weekly", 4, 0)
      last = at(2026, 11, 22, 4, 10).to_unix
      Hotdish::Backups::Due.overdue?(weekly, at(2026, 11, 29, 20), 0_i64, last).should be_false
      Hotdish::Backups::Due.overdue?(weekly, at(2026, 11, 30, 4), 0_i64, last).should be_false
      Hotdish::Backups::Due.overdue?(weekly, at(2026, 11, 30, 4, 11), 0_i64, last).should be_true
    end

    it "is never overdue when off" do
      Hotdish::Backups::Due.overdue?(schedule("off"), at(2026, 12, 2, 3), 0_i64, nil).should be_false
    end
  end

  describe "drills" do
    now = at(2026, 12, 1, 12)

    it "is due when never run and a backup exists" do
      Hotdish::Backups::Due.drill_due?(30, now, nil, nil, true).should be_true
      Hotdish::Backups::Due.drill_due?(30, now, nil, nil, false).should be_false
      Hotdish::Backups::Due.drill_due?(0, now, nil, nil, true).should be_false
    end

    it "waits for the interval" do
      Hotdish::Backups::Due.drill_due?(30, now, (now - 29.days).to_unix, nil, true).should be_false
      Hotdish::Backups::Due.drill_due?(30, now, (now - 31.days).to_unix, nil, true).should be_true
    end

    it "backs off for a day after a skip" do
      Hotdish::Backups::Due.drill_due?(30, now, nil, (now - 2.hours).to_unix, true).should be_false
      Hotdish::Backups::Due.drill_due?(30, now, nil, (now - 25.hours).to_unix, true).should be_true
    end

    it "flags overdue drills after interval plus grace" do
      Hotdish::Backups::Due.drill_overdue?(30, now, (now - 36.days).to_unix, nil, 7.0).should be_false
      Hotdish::Backups::Due.drill_overdue?(30, now, (now - 38.days).to_unix, nil, 7.0).should be_true
      Hotdish::Backups::Due.drill_overdue?(30, now, nil, (now - 40.days).to_unix, 7.0).should be_true
      Hotdish::Backups::Due.drill_overdue?(30, now, nil, nil, 7.0).should be_false
      Hotdish::Backups::Due.drill_overdue?(0, now, nil, (now - 400.days).to_unix, 7.0).should be_false
    end

    it "knows the backup window, including one that wraps midnight" do
      Hotdish::Backups::Due.in_window?(3, 1, 6).should be_true
      Hotdish::Backups::Due.in_window?(6, 1, 6).should be_false
      Hotdish::Backups::Due.in_window?(0, 1, 6).should be_false
      Hotdish::Backups::Due.in_window?(23, 22, 4).should be_true
      Hotdish::Backups::Due.in_window?(2, 22, 4).should be_true
      Hotdish::Backups::Due.in_window?(12, 22, 4).should be_false
      Hotdish::Backups::Due.in_window?(12, 5, 5).should be_false
    end
  end
end
