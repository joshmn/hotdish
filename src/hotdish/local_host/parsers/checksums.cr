require "../../host"

module Hotdish
  class LocalHost < Host
    module Parsers
      module Checksums
        def self.find(text : String, file_name : String) : String?
          text.each_line do |line|
            digest, _, name = line.strip.partition(/\s+/)
            next unless digest.matches?(/\A[0-9a-fA-F]{64}\z/)
            return digest.downcase if name.lstrip('*') == file_name
          end
          nil
        end
      end
    end
  end
end
