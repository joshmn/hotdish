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
        value = bytes.to_f
        return "#{value.to_i64} B" if value < 1024
        labels = {"KB", "MB", "GB", "TB"}
        index = -1
        while value >= 1024 && index < labels.size - 1
          value /= 1024
          index += 1
        end
        "#{trim(value)} #{labels[index]}"
      end

      def self.format_rate(bytes_per_second : Int | Float) : String
        "#{format_bytes(bytes_per_second)}/s"
      end

      def self.format_duration(seconds : Int | Float) : String
        total = seconds.to_i64
        return "#{total}s" if total < 60
        return "#{total // 60}m#{total % 60}s" if total < 3600
        "#{total // 3600}h#{(total % 3600) // 60}m"
      end

      private def self.trim(value : Float64) : String
        return value.round.to_i64.to_s if value >= 100
        rounded = value.round(1)
        rounded == rounded.to_i64 ? rounded.to_i64.to_s : rounded.to_s
      end
    end
  end
end
