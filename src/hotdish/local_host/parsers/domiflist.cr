require "../../host"

module Hotdish
  class LocalHost < Host
    module Parsers
      module Domiflist
        record Row, interface : String, type : String, source : String, model : String, mac : String

        MAC = /\A(?:[0-9a-f]{2}:){5}[0-9a-f]{2}\z/i

        def self.parse(text : String) : Array(Row)
          rows = [] of Row
          text.each_line do |line|
            fields = line.split
            next unless fields.size >= 5
            mac = fields[-1]
            next unless MAC.matches?(mac)
            rows << Row.new(fields[0], fields[1], fields[2], fields[3], mac.downcase)
          end
          rows
        end

        def self.macs(text : String) : Array(String)
          parse(text).map(&.mac)
        end
      end
    end
  end
end
