require "./backups"

module Hotdish
  module Backups
    module ScheduleDefaults
      FREQUENCY     = "backup.frequency"
      HOUR          = "backup.hour"
      WEEKDAY       = "backup.weekday"
      KEEP_DAILY    = "backup.keep_daily"
      KEEP_WEEKLY   = "backup.keep_weekly"
      KEEP_MONTHLY  = "backup.keep_monthly"
      MAX_AGE_DAYS  = "backup.max_age_days"
      MAX_SIZE_GB   = "backup.max_size_gb"
      WARN_TOTAL_GB = "backup.warn_total_gb"
      FULL_EVERY    = "backup.full_every_days"
      COPY_METHOD   = "backup.copy_method"
      COPY_METHODS  = {"host", "stream"}

      TIMING = {FREQUENCY, HOUR, WEEKDAY}

      KEYS = [FREQUENCY, HOUR, WEEKDAY, KEEP_DAILY, KEEP_WEEKLY, KEEP_MONTHLY, MAX_AGE_DAYS, MAX_SIZE_GB, FULL_EVERY, COPY_METHOD]

      KEEP_DAILY_MAX   =         365
      KEEP_WEEKLY_MAX  =         520
      KEEP_MONTHLY_MAX =         240
      MAX_AGE_MAX      =        3650
      SIZE_GB_MAX      =   1_000_000
      WARN_GB_MAX      = 100_000_000

      def self.frequency : String
        value = Settings.string(FREQUENCY)
        {"daily", "weekly", "off"}.includes?(value) ? value : "daily"
      end

      def self.copy_method : String
        value = Settings.string(COPY_METHOD)
        COPY_METHODS.includes?(value) ? value : "host"
      end

      def self.hour : Int32
        Settings.int(HOUR).clamp(0, 23)
      end

      def self.weekday : Int32
        Settings.int(WEEKDAY).clamp(0, 6)
      end

      def self.keep_daily : Int32
        Settings.int(KEEP_DAILY).clamp(1, KEEP_DAILY_MAX)
      end

      def self.keep_weekly : Int32
        Settings.int(KEEP_WEEKLY).clamp(0, KEEP_WEEKLY_MAX)
      end

      def self.keep_monthly : Int32
        Settings.int(KEEP_MONTHLY).clamp(0, KEEP_MONTHLY_MAX)
      end

      def self.max_age_days : Int32?
        positive(MAX_AGE_DAYS, MAX_AGE_MAX)
      end

      def self.max_size_gb : Int32?
        positive(MAX_SIZE_GB, SIZE_GB_MAX)
      end

      def self.warn_total_gb : Int32?
        positive(WARN_TOTAL_GB, WARN_GB_MAX)
      end

      def self.gb_text(bytes : Int64) : String
        gb = bytes.to_f / GIB
        rounded = gb >= 10 ? gb.round.to_i64.to_s : gb.round(1).to_s.chomp(".0")
        "#{rounded} GB"
      end

      private def self.positive(key : String, limit : Int32) : Int32?
        value = Settings.string(key).strip.to_i?
        return nil unless value && value > 0
        {value, limit}.min
      end
    end
  end
end
