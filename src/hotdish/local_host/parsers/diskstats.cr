require "../../host"

module Hotdish
  class LocalHost < Host
    module Parsers
      module Diskstats
        SECTOR_BYTES = 512_i64

        record Counters, read_bytes : Int64, write_bytes : Int64

        IGNORED   = /\A(loop|ram|nbd|zram|dm-|md|sr|fd)\d*/
        PARTITION = /\A(?:(?:sd|vd|xvd|hd)[a-z]+\d+|(?:nvme\d+n\d+|mmcblk\d+)p\d+)\z/

        def self.whole_disk?(name : String) : Bool
          !IGNORED.matches?(name) && !PARTITION.matches?(name)
        end

        def self.parse(text : String) : Hash(String, Counters)
          result = {} of String => Counters
          text.each_line do |line|
            fields = line.split
            next unless fields.size >= 10
            name = fields[2]
            next unless whole_disk?(name)
            reads = fields[5].to_i64? || next
            writes = fields[9].to_i64? || next
            result[name] = Counters.new(reads * SECTOR_BYTES, writes * SECTOR_BYTES)
          end
          result
        end

        def self.totals(counters : Hash(String, Counters)) : Counters
          Counters.new(counters.each_value.sum(0_i64, &.read_bytes), counters.each_value.sum(0_i64, &.write_bytes))
        end
      end
    end
  end
end
