require "./backups"

module Hotdish
  module Backups
    record JobInfo,
      job_type : String,
      operation : String?,
      elapsed_ms : Int64?,
      processed : Int64?,
      remaining : Int64?,
      total : Int64? do
      def active? : Bool
        job_type.in?("Bounded", "Unbounded")
      end

      def completed? : Bool
        job_type == "Completed"
      end

      def failed? : Bool
        job_type == "Failed"
      end

      def cancelled? : Bool
        job_type == "Cancelled"
      end

      def none? : Bool
        job_type == "None"
      end

      def percent : Float64?
        total = @total
        processed = @processed
        return nil unless total && processed && total > 0
        (processed * 100.0 / total).clamp(0.0, 100.0).round(1)
      end

      UNITS = {"B" => 1_i64, "bytes" => 1_i64, "KiB" => 1024_i64, "MiB" => 1024_i64 ** 2, "GiB" => 1024_i64 ** 3, "TiB" => 1024_i64 ** 4, "PiB" => 1024_i64 ** 5}

      def self.parse(text : String) : JobInfo
        fields = {} of String => String
        text.each_line do |line|
          key, separator, value = line.partition(':')
          next if separator.empty?
          fields[key.strip] = value.strip
        end
        new(
          fields["Job type"]? || "None",
          fields["Operation"]?,
          fields["Time elapsed"]?.try { |value| value[/\d+/]?.try(&.to_i64) },
          size(fields, "Data processed", "File processed"),
          size(fields, "Data remaining", "File remaining"),
          size(fields, "Data total", "File total")
        )
      end

      def self.parse_size(text : String) : Int64?
        match = text.strip.match(/\A(\d+(?:\.\d+)?)\s*([A-Za-z]*)\z/)
        return nil unless match
        unit = match[2].empty? ? "B" : match[2]
        factor = UNITS[unit]?
        return nil unless factor
        (match[1].to_f * factor).round.to_i64
      end

      private def self.size(fields : Hash(String, String), *keys : String) : Int64?
        keys.each do |key|
          value = fields[key]?
          next unless value
          parsed = parse_size(value)
          return parsed if parsed
        end
        nil
      end
    end
  end
end
