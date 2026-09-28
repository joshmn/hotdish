require "../../host"

module Hotdish
  class LocalHost < Host
    module Parsers
      module OsinfoList
        def self.parse(text : String) : Set(String)
          ids = Set(String).new
          text.each_line do |line|
            line.split(/[\s,]+/).each do |token|
              ids << token if token.matches?(/\A[a-z][a-z0-9.\-]*\z/)
            end
          end
          ids
        end
      end
    end
  end
end
