require "./schedule"

module Hotdish
  module Snapshots
    module Due
      RETRY_AFTER  = 10.minutes
      MAX_FAILURES = 3
      GRACE        = 3.hours

      record Run, slot_at : Int64, started_at : Int64, status : String, final : Bool = false

      def self.latest_slot(schedule : Schedule, now : Time) : Time?
        case schedule.frequency
        when "hourly"
          top = now - now.minute.minutes - now.second.seconds - now.nanosecond.nanoseconds
          candidate = top + schedule.minute.minutes
          candidate > now ? candidate - 1.hour : candidate
        when "daily"
          candidate = at(now, schedule)
          candidate > now ? at(now.shift(days: -1), schedule) : candidate
        when "weekly"
          back = ((now.day_of_week.value % 7) - schedule.weekday) % 7
          candidate = at(now.shift(days: -back), schedule)
          candidate > now ? at(now.shift(days: -back - 7), schedule) : candidate
        end
      end

      def self.next_slot(schedule : Schedule, now : Time) : Time?
        slot = latest_slot(schedule, now) || return
        case schedule.frequency
        when "hourly" then slot + 1.hour
        when "weekly" then at(slot.shift(days: 7), schedule)
        else               at(slot.shift(days: 1), schedule)
        end
      end

      def self.grace(schedule : Schedule) : Time::Span
        {schedule.interval, GRACE}.min
      end

      def self.due?(schedule : Schedule, now : Time, runs : Array(Run)) : Bool
        slot = latest_slot(schedule, now) || return false
        return false if now - slot >= grace(schedule)
        slot_due?(slot.to_unix, now, runs)
      end

      def self.slot_due?(slot_at : Int64, now : Time, runs : Array(Run)) : Bool
        in_slot = runs.select { |run| run.slot_at == slot_at }
        return true if in_slot.empty?
        return false if in_slot.any? { |run| run.status.in?("running", "succeeded") }
        return false if in_slot.any? { |run| run.status == "skipped" && run.final }
        return false if in_slot.count { |run| run.status == "failed" } >= MAX_FAILURES
        last = in_slot.max_of(&.started_at)
        now.to_unix >= last + RETRY_AFTER.total_seconds.to_i64
      end

      private def self.at(time : Time, schedule : Schedule) : Time
        Time.local(time.year, time.month, time.day, schedule.hour, schedule.minute, 0, location: time.location)
      end
    end
  end
end
