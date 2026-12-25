require "../../host"

module Hotdish
  class LocalHost < Host
    module Parsers
      module ProcFs
        record CpuTimes, total : Int64, idle : Int64

        record Memory, total_kb : Int64, available_kb : Int64, swap_total_kb : Int64?, swap_free_kb : Int64?, hardware_corrupted_kb : Int64?

        record Load, load1 : Float64, load5 : Float64, load15 : Float64

        def self.cpu_times(text : String) : CpuTimes
          line = text.lines.find(&.starts_with?("cpu ")) || raise Error.new("no aggregate cpu line in /proc/stat")
          values = line.split[1..].map { |field| field.to_i64? || 0_i64 }
          idle = (values[3]? || 0_i64) + (values[4]? || 0_i64)
          total = values.first(8).sum
          CpuTimes.new(total, idle)
        end

        def self.memory(text : String) : Memory
          fields = {} of String => Int64
          text.each_line do |line|
            key, separator, rest = line.partition(":")
            next if separator.empty?
            value = rest.split.first?.try(&.to_i64?)
            fields[key] = value if value
          end
          total = fields["MemTotal"]? || raise Error.new("no MemTotal in /proc/meminfo")
          available = fields["MemAvailable"]? || ((fields["MemFree"]? || 0_i64) + (fields["Buffers"]? || 0_i64) + (fields["Cached"]? || 0_i64))
          Memory.new(total, available, fields["SwapTotal"]?, fields["SwapFree"]?, fields["HardwareCorrupted"]?)
        end

        def self.load(text : String) : Load
          fields = text.split
          Load.new(fields[0]?.try(&.to_f?) || 0.0, fields[1]?.try(&.to_f?) || 0.0, fields[2]?.try(&.to_f?) || 0.0)
        end

        def self.uptime(text : String) : Int64
          text.split.first?.try(&.to_f?).try(&.to_i64) || 0_i64
        end
      end
    end
  end
end
