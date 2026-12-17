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
      custom_size : Bool = true,
      copy_method : String? = nil do
      include JSON::Serializable

      COLUMNS        = "vm_id, frequency, hour, weekday, keep_daily, keep_weekly, drill_interval_days, full_every_days, keep_monthly, max_age_days, max_size_gb, custom_timing, custom_retention, custom_size, copy_method"
      FREQUENCIES    = ["daily", "weekly", "off"]
      FULL_EVERY_MAX = 90
      WEEKDAYS       = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]
      GROUPS         = ["timing", "retention", "size_limit", "full_every", "copy"]

      DRILL_DAYS = 0

      INSERT_SQL = "INSERT INTO backup_schedules (vm_id, drill_interval_days) VALUES (?, #{DRILL_DAYS})"

      def self.default(vm_id : Int64) : Schedule
        new(vm_id, "daily", 3, 0, 7, 4, DRILL_DAYS, nil, 0, nil, nil, false, false, false).resolved
      end

      def self.from_rs(rs : DB::ResultSet) : Schedule
        new(rs.read(Int64), rs.read(String), rs.read(Int32), rs.read(Int32), rs.read(Int32), rs.read(Int32), rs.read(Int32), rs.read(Int32?),
          rs.read(Int32), rs.read(Int32?), rs.read(Int32?), rs.read(Int64) != 0, rs.read(Int64) != 0, rs.read(Int64) != 0, rs.read(String?))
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

      def stream? : Bool
        (copy_method || ScheduleDefaults.copy_method) == "stream"
      end

      def max_bytes : Int64?
        max_size_gb.try { |gigabytes| gigabytes.to_i64 * GIB }
      end

      def uses_defaults?(group : String) : Bool
        case group
        when "timing"     then !custom_timing
        when "retention"  then !custom_retention
        when "size_limit" then !custom_size
        when "full_every" then full_every_days.nil?
        when "copy"       then copy_method.nil?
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

      def validate! : Nil
        validate_timing!
        validate_retention!
        validate_size!
        raise ValidationError.new("drill interval has to be 0 to 365 days, and 0 turns drills off") unless (0..365).includes?(drill_interval_days)
        if method = copy_method
          raise ValidationError.new("copy method has to be host or stream") unless ScheduleDefaults::COPY_METHODS.includes?(method)
        end
        if days = full_every_days
          unless (0..Schedule::FULL_EVERY_MAX).includes?(days)
            raise ValidationError.new("full backup interval has to be 0 to #{Schedule::FULL_EVERY_MAX} days, and 0 makes every backup a full copy")
          end
        end
      end

      def audit_details : Hash(String, String)
        {
          "summary"             => summary,
          "keep_daily"          => keep_daily.to_s,
          "keep_weekly"         => keep_weekly.to_s,
          "keep_monthly"        => keep_monthly.to_s,
          "max_age_days"        => max_age_days.try(&.to_s) || "none",
          "max_size_gb"         => max_size_gb.try(&.to_s) || "none",
          "drill_interval_days" => drill_interval_days.to_s,
          "full_every_days"     => full_every_days.try(&.to_s) || "default",
          "copy_method"         => copy_method || "default",
          "uses_defaults"       => Schedule::GROUPS.select { |group| uses_defaults?(group) }.join(" ").presence || "none",
        }
      end

      private def validate_timing! : Nil
        return unless custom_timing
        raise ValidationError.new("frequency has to be daily, weekly or off") unless FREQUENCIES.includes?(frequency)
        raise ValidationError.new("hour has to be 0 to 23") unless (0..23).includes?(hour)
        raise ValidationError.new("weekday has to be 0 (Sunday) to 6 (Saturday)") unless (0..6).includes?(weekday)
      end

      private def validate_retention! : Nil
        return unless custom_retention
        raise ValidationError.new("keep daily has to be at least 1") if keep_daily < 1
        raise ValidationError.new("keep daily can't go above #{ScheduleDefaults::KEEP_DAILY_MAX}") if keep_daily > ScheduleDefaults::KEEP_DAILY_MAX
        raise ValidationError.new("keep weekly has to be 0 to #{ScheduleDefaults::KEEP_WEEKLY_MAX}") unless (0..ScheduleDefaults::KEEP_WEEKLY_MAX).includes?(keep_weekly)
        raise ValidationError.new("keep monthly has to be 0 to #{ScheduleDefaults::KEEP_MONTHLY_MAX}") unless (0..ScheduleDefaults::KEEP_MONTHLY_MAX).includes?(keep_monthly)
        if days = max_age_days
          raise ValidationError.new("maximum age has to be 1 to #{ScheduleDefaults::MAX_AGE_MAX} days, or blank for no limit") unless (1..ScheduleDefaults::MAX_AGE_MAX).includes?(days)
        end
      end

      private def validate_size! : Nil
        return unless custom_size
        if gigabytes = max_size_gb
          raise ValidationError.new("maximum size has to be 1 to #{ScheduleDefaults::SIZE_GB_MAX} GB, or blank for no limit") unless (1..ScheduleDefaults::SIZE_GB_MAX).includes?(gigabytes)
        end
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
