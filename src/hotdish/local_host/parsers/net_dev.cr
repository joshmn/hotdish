require "../../host"

module Hotdish
  class LocalHost < Host
    module Parsers
      module NetDev
        record Counters, rx_bytes : Int64, tx_bytes : Int64

        IGNORED = /\A(lo|vnet\d*|tap.*|veth.*|docker\d*|virbr\d*(-nic)?)\z/

        def self.physical?(name : String) : Bool
          !IGNORED.matches?(name)
        end

        def self.parse(text : String) : Hash(String, Counters)
          result = {} of String => Counters
          text.each_line do |line|
            name, separator, rest = line.partition(":")
            next if separator.empty?
            name = name.strip
            next unless physical?(name)
            fields = rest.split
            next unless fields.size >= 9
            rx = fields[0].to_i64? || next
            tx = fields[8].to_i64? || next
            result[name] = Counters.new(rx, tx)
          end
          result
        end
      end
    end
  end
end
