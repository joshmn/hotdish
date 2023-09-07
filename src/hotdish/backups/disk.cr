require "./backups"

module Hotdish
  module Backups
    module Disk
      def self.free_bytes(path : String) : Int64
        result = Shell.run!("df", ["-Pk", path], timeout: 30.seconds)
        parse_free(result.stdout, path)
      end

      def self.parse_free(output : String, path : String = "") : Int64
        line = output.lines.reject(&.strip.empty?).last? || raise Error.new("couldn't read free space for #{path}")
        match = line.match(/\s(\d+)\s+(\d+)\s+(\d+)\s+\d+%\s/) || raise Error.new("couldn't read free space for #{path}")
        match[3].to_i64 * 1024
      end
    end
  end
end
