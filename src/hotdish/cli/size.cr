require "../byte_size"
require "../duration_text"
require "./errors"

module Hotdish
  module CLI
    module Size
      UNITS = {"k" => 1_i64 << 10, "m" => 1_i64 << 20, "g" => 1_i64 << 30, "t" => 1_i64 << 40}

      def self.parse_bytes(text : String, default_unit : String) : Int64
        match = text.strip.downcase.match(/\A(\d+(?:\.\d+)?)\s*(?:([kmgt])(?:i?b)?)?\z/)
        raise UsageError.new("#{text} isn't a size, use something like 4G or 512M") unless match
        unit = match[2]? || default_unit
        (match[1].to_f * UNITS[unit]).to_i64
      end

      def self.ram_mb(text : String) : Int64
        mb = parse_bytes(text, "m") // UNITS["m"]
        raise UsageError.new("ram needs to be at least 1M") if mb < 1
        mb
      end

      def self.disk_gb(text : String) : Int64
        bytes = parse_bytes(text, "g")
        raise UsageError.new("disk needs a whole number of gigabytes, like 40G") if bytes < UNITS["g"] || bytes % UNITS["g"] != 0
        bytes // UNITS["g"]
      end

      def self.format_bytes(bytes : Int | Float) : String
        ByteSize.new(bytes, 4).precise
      end

      def self.format_rate(bytes_per_second : Int | Float) : String
        "#{format_bytes(bytes_per_second)}/s"
      end

      def self.format_duration(seconds : Int | Float) : String
        DurationText.new(seconds).compact
      end
    end
  end
end
