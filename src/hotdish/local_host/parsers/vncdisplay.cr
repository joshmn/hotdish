require "../../host"

module Hotdish
  class LocalHost < Host
    module Parsers
      module Vncdisplay
        BASE_PORT = 5900

        def self.parse(text : String) : Int32?
          line = text.lines.map(&.strip).find { |candidate| !candidate.empty? }
          return unless line
          display = line.rpartition(":")[2].to_i?
          return unless display && display >= 0
          BASE_PORT + display
        end
      end
    end
  end
end
