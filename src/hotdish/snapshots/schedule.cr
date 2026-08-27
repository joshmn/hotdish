require "json"
require "../settings"
require "./errors"

module Hotdish
  module Snapshots
    record Schedule,
      frequency : String,
      hour : Int32,
      minute : Int32,
      weekday : Int32,
      running_only : Bool,
      keep : Int32,
      max_age_days : Int32,
      max_gb : Int32 do
      include JSON::Serializable

      FREQUENCIES = ["off", "hourly", "daily", "weekly"]
      WEEKDAYS    = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]
      GIB         = 1024_i64 * 1024 * 1024

      def off? : Bool
        frequency == "off"
      end

      def hourly? : Bool
        frequency == "hourly"
      end

      def weekly? : Bool
        frequency == "weekly"
      end

      def interval : Time::Span
        case frequency
        when "hourly" then 1.hour
        when "weekly" then 7.days
        else               1.day
        end
      end

      def max_bytes : Int64?
        max_gb > 0 ? max_gb.to_i64 * GIB : nil
      end

      def max_age : Time::Span?
        max_age_days > 0 ? max_age_days.days : nil
      end

      def time_text : String
        "#{hour.to_s.rjust(2, '0')}:#{minute.to_s.rjust(2, '0')}"
      end

      def summary : String
        case frequency
        when "hourly" then minute.zero? ? "Every hour, on the hour" : "Every hour, #{minute} minutes past"
        when "daily"  then "Every day at #{time_text}"
        when "weekly" then "Every #{WEEKDAYS[weekday]} at #{time_text}"
        else               "Off"
        end
      end

      def retention_text : String
        parts = ["Keeps the last #{keep} automatic #{keep == 1 ? "snapshot" : "snapshots"}"]
        parts << "deletes them after #{max_age_days} #{max_age_days == 1 ? "day" : "days"}" if max_age_days > 0
        parts << (max_gb > 0 ? "using at most #{max_gb} GB of disk" : "with no disk space limit")
        parts.join(", ") + "."
      end

      def running_text : String
        running_only ? "Skips the VM while it's stopped." : "Runs whether the VM is on or off."
      end
    end

    @[JSON::Serializable::Options(emit_nulls: true)]
    record Override,
      frequency : String? = nil,
      hour : Int32? = nil,
      minute : Int32? = nil,
      weekday : Int32? = nil,
      running_only : Bool? = nil,
      keep : Int32? = nil,
      max_age_days : Int32? = nil,
      max_gb : Int32? = nil do
      include JSON::Serializable

      FIELDS = ["frequency", "hour", "minute", "weekday", "running_only", "keep", "max_age_days", "max_gb"]

      def empty? : Bool
        fields.empty?
      end

      def fields : Array(String)
        set = [] of String
        set << "frequency" if frequency
        set << "hour" if hour
        set << "minute" if minute
        set << "weekday" if weekday
        set << "running_only" unless running_only.nil?
        set << "keep" if keep
        set << "max_age_days" if max_age_days
        set << "max_gb" if max_gb
        set
      end

      def apply(base : Schedule) : Schedule
        running = running_only
        Schedule.new(
          frequency || base.frequency,
          hour || base.hour,
          minute || base.minute,
          weekday || base.weekday,
          running.nil? ? base.running_only : running,
          keep || base.keep,
          max_age_days || base.max_age_days,
          max_gb || base.max_gb
        )
      end

      def values : Hash(String, String)
        hash = {} of String => String
        frequency.try { |value| hash["frequency"] = value }
        hour.try { |value| hash["hour"] = value.to_s }
        minute.try { |value| hash["minute"] = value.to_s }
        weekday.try { |value| hash["weekday"] = value.to_s }
        running_only.try { |value| hash["running_only"] = value.to_s }
        keep.try { |value| hash["keep"] = value.to_s }
        max_age_days.try { |value| hash["max_age_days"] = value.to_s }
        max_gb.try { |value| hash["max_gb"] = value.to_s }
        hash
      end
    end
  end
end
