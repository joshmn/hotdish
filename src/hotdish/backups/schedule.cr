require "json"
require "./backups"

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
      full_every_days : Int32? = nil do
      include JSON::Serializable

      COLUMNS        = "vm_id, frequency, hour, weekday, keep_daily, keep_weekly, drill_interval_days, full_every_days"
      FREQUENCIES    = ["daily", "weekly", "off"]
      FULL_EVERY_MAX = 90
      WEEKDAYS       = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]

      def self.default(vm_id : Int64) : Schedule
        new(vm_id, "daily", 3, 0, 7, 4, 30)
      end

      def self.from_rs(rs : DB::ResultSet) : Schedule
        new(rs.read(Int64), rs.read(String), rs.read(Int32), rs.read(Int32), rs.read(Int32), rs.read(Int32), rs.read(Int32), rs.read(Int32?))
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
