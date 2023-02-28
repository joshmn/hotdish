require "./backups"

module Hotdish
  module Backups
    module Due
      RETRY_AFTER  = 30.minutes
      MAX_ATTEMPTS = 3

      record Run, started_at : Int64, finished_at : Int64?, status : String

      def self.latest_slot(frequency : String, hour : Int32, weekday : Int32, now : Time) : Time?
        case frequency
        when "daily"
          candidate = at_hour(now, hour)
          candidate > now ? at_hour(now.shift(days: -1), hour) : candidate
        when "weekly"
          back = ((now.day_of_week.value % 7) - weekday) % 7
          candidate = at_hour(now.shift(days: -back), hour)
          candidate > now ? at_hour(now.shift(days: -back - 7), hour) : candidate
        end
      end

      def self.latest_slot(schedule : Schedule, now : Time) : Time?
        latest_slot(schedule.frequency, schedule.hour, schedule.weekday, now)
      end

      def self.next_slot(schedule : Schedule, now : Time) : Time?
        slot = latest_slot(schedule, now)
        return nil unless slot
        at_hour(slot.shift(days: step(schedule)), schedule.hour)
      end

      def self.previous_slot(schedule : Schedule, slot : Time) : Time
        at_hour(slot.shift(days: -step(schedule)), schedule.hour)
      end

      def self.due?(schedule : Schedule, now : Time, runs : Array(Run)) : Bool
        slot = latest_slot(schedule, now)
        return false unless slot
        slot_due?(slot, now, runs)
      end

      def self.slot_due?(slot : Time, now : Time, runs : Array(Run)) : Bool
        since = slot.to_unix
        in_slot = runs.select { |run| run.started_at >= since }
        return true if in_slot.empty?
        return false if in_slot.any? { |run| run.status != "failed" }
        return false if in_slot.size >= MAX_ATTEMPTS
        last = in_slot.max_of { |run| run.finished_at || run.started_at }
        now.to_unix >= last + RETRY_AFTER.total_seconds.to_i64
      end

      def self.overdue?(schedule : Schedule, now : Time, created_at : Int64, last_success : Int64?, after : Time::Span = 24.hours) : Bool
        latest = latest_slot(schedule, now)
        return false unless latest
        [latest, previous_slot(schedule, latest)].any? do |slot|
          slot.to_unix >= created_at &&
            (last_success.nil? || last_success < slot.to_unix) &&
            now >= slot + after
        end
      end

      def self.drill_due?(interval_days : Int32, now : Time, last_run_at : Int64?, last_skipped_at : Int64?, has_backup : Bool) : Bool
        return false unless interval_days > 0 && has_backup
        return false if last_skipped_at && now.to_unix - last_skipped_at < 86_400
        return true unless last_run_at
        now.to_unix - last_run_at >= interval_days.to_i64 * 86_400
      end

      def self.drill_overdue?(interval_days : Int32, now : Time, last_pass_at : Int64?, first_backup_at : Int64?, grace_days : Float64) : Bool
        return false unless interval_days > 0
        base = last_pass_at || first_backup_at
        return false unless base
        now.to_unix - base > ((interval_days + grace_days) * 86_400).to_i64
      end

      def self.in_window?(hour : Int32, window_start : Int32, window_end : Int32) : Bool
        return false if window_start == window_end
        if window_start < window_end
          hour >= window_start && hour < window_end
        else
          hour >= window_start || hour < window_end
        end
      end

      private def self.step(schedule : Schedule) : Int32
        schedule.weekly? ? 7 : 1
      end

      private def self.at_hour(time : Time, hour : Int32) : Time
        Time.local(time.year, time.month, time.day, hour, 0, 0, location: time.location)
      end
    end
  end
end
