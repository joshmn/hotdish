require "json"
require "./backups"
require "./schedule_defaults"

module Hotdish
  module Backups
    record Schedule,
      vm_id : Int64,
      frequency : String,
      hour : Int32,
      weekday : Int32,
      keep_daily : Int32,
      keep_weekly : Int32,
      drill_interval_days : Int32,
      full_every_days : Int32? = nil,
      keep_monthly : Int32 = 0,
      max_age_days : Int32? = nil,
      max_size_gb : Int32? = nil,
      custom_timing : Bool = true,
      custom_retention : Bool = true,
      custom_size : Bool = true do
      include JSON::Serializable

      COLUMNS        = "vm_id, frequency, hour, weekday, keep_daily, keep_weekly, drill_interval_days, full_every_days, keep_monthly, max_age_days, max_size_gb, custom_timing, custom_retention, custom_size"
      FREQUENCIES    = ["daily", "weekly", "off"]
      FULL_EVERY_MAX = 90
      WEEKDAYS       = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]
      GROUPS         = ["timing", "retention", "size_limit", "full_every"]

      def self.default(vm_id : Int64) : Schedule
        new(vm_id, "daily", 3, 0, 7, 4, 30, nil, 0, nil, nil, false, false, false).resolved
      end

      def self.from_rs(rs : DB::ResultSet) : Schedule
        new(rs.read(Int64), rs.read(String), rs.read(Int32), rs.read(Int32), rs.read(Int32), rs.read(Int32), rs.read(Int32), rs.read(Int32?),
          rs.read(Int32), rs.read(Int32?), rs.read(Int32?), rs.read(Int64) != 0, rs.read(Int64) != 0, rs.read(Int64) != 0)
      end

      def resolved : Schedule
        result = self
        unless custom_timing
          result = result.copy_with(frequency: ScheduleDefaults.frequency, hour: ScheduleDefaults.hour, weekday: ScheduleDefaults.weekday)
        end
        unless custom_retention
          result = result.copy_with(keep_daily: ScheduleDefaults.keep_daily, keep_weekly: ScheduleDefaults.keep_weekly,
            keep_monthly: ScheduleDefaults.keep_monthly, max_age_days: ScheduleDefaults.max_age_days)
        end
        result = result.copy_with(max_size_gb: ScheduleDefaults.max_size_gb) unless custom_size
        result
      end

      def off? : Bool
        frequency == "off"
      end

      def weekly? : Bool
        frequency == "weekly"
      end

      def full_every : Int32
        (full_every_days || Settings.int("backup.full_every_days")).clamp(0, FULL_EVERY_MAX)
      end

      def max_bytes : Int64?
        max_size_gb.try { |gb| gb.to_i64 * GIB }
      end

      def uses_defaults?(group : String) : Bool
        case group
        when "timing"     then !custom_timing
        when "retention"  then !custom_retention
        when "size_limit" then !custom_size
        when "full_every" then full_every_days.nil?
        else                   false
        end
      end

      def uses_defaults : Hash(String, Bool)
        GROUPS.to_h { |group| {group, uses_defaults?(group)} }
      end

      def all_defaults? : Bool
        GROUPS.all? { |group| uses_defaults?(group) }
      end

      def drills_enabled? : Bool
        drill_interval_days > 0
      end

      def summary : String
        case frequency
        when "daily"  then "daily at #{hour.to_s.rjust(2, '0')}:00"
        when "weekly" then "#{WEEKDAYS[weekday]}s at #{hour.to_s.rjust(2, '0')}:00"
        else               "off"
        end
      end
    end
  end
end
