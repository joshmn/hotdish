module Hotdish
  module Monitoring
    struct Period
      CUSTOM    = "custom"
      DEFAULT   = "1h"
      MIN_SPAN  = 60_i64
      RETENTION = 90_i64 * 86400
      MAX_SPAN  = RETENTION

      PRESETS = {
        "5m"  => {5.minutes, "Last 5 minutes"},
        "15m" => {15.minutes, "Last 15 minutes"},
        "30m" => {30.minutes, "Last 30 minutes"},
        "1h"  => {1.hour, "Last hour"},
        "3h"  => {3.hours, "Last 3 hours"},
        "6h"  => {6.hours, "Last 6 hours"},
        "12h" => {12.hours, "Last 12 hours"},
        "24h" => {24.hours, "Last 24 hours"},
        "3d"  => {3.days, "Last 3 days"},
        "7d"  => {7.days, "Last 7 days"},
        "14d" => {14.days, "Last 14 days"},
        "30d" => {30.days, "Last 30 days"},
        "90d" => {90.days, "Last 90 days"},
      }

      getter key : String
      getter from : Int64
      getter to : Int64

      def initialize(@key : String, @from : Int64, @to : Int64)
      end

      def custom? : Bool
        key == CUSTOM
      end

      def span : Int64
        to - from
      end

      def self.keys : Array(String)
        PRESETS.keys
      end

      def self.labels : Hash(String, String)
        PRESETS.transform_values(&.[1])
      end

      def self.range_list : String
        "#{keys[0...-1].join(", ")} or #{keys.last}"
      end

      def self.preset?(key : String?) : Bool
        !key.nil? && PRESETS.has_key?(key)
      end

      def self.preset(key : String, now : Int64) : Period
        span = PRESETS[key][0].total_seconds.to_i64
        new(key, now - span, now)
      end

      def self.custom(from_text : String?, to_text : String?, now : Int64) : Period | String
        from = from_text.try(&.strip.to_i64?)
        to = to_text.try(&.strip.to_i64?)
        return "from and to have to be unix timestamps in seconds" unless from && to
        return "the end has to be after the start" unless to > from
        return "the start can't be in the future" unless from < now
        to = {to, now}.min
        return "a custom range has to be at least a minute long" if to - from < MIN_SPAN
        return "a custom range can't be longer than 90 days" if to - from > MAX_SPAN
        return "history only goes back 90 days" if from < now - RETENTION
        new(CUSTOM, from, to)
      end

      def self.resolve(range : String?, from_text : String?, to_text : String?, now : Int64) : {Period, String?}
        return {preset(range.not_nil!, now), nil} if preset?(range)
        if from_text || to_text
          result = custom(from_text, to_text, now)
          return {result, nil} if result.is_a?(Period)
          return {preset(DEFAULT, now), result}
        end
        {preset(DEFAULT, now), nil}
      end
    end

    RANGES = Period::PRESETS.transform_values(&.[0])
  end
end
