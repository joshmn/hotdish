require "../../host"

module Hotdish
  class LocalHost < Host
    module Parsers
      module DomainList
        def self.parse(text : String) : Array(String)
          text.lines.map(&.strip).reject(&.empty?)
        end
      end
    end
  end
end
