require "../../host"

module Hotdish
  class LocalHost < Host
    module Parsers
      module Checksums
        record Found, algorithm : String, hex : String

        HEX_LENGTHS = {64 => "sha256", 128 => "sha512"}
        BSD_LINE    = /\A(SHA256|SHA512)\s*\((.+)\)\s*=\s*([0-9a-fA-F]+)\z/

        def self.find(text : String, file_name : String) : String?
          found = find_digest(text, file_name)
          found && found.algorithm == "sha256" ? found.hex : nil
        end

        def self.find_digest(text : String, file_name : String) : Found?
          text.each_line do |line|
            stripped = line.strip
            if match = BSD_LINE.match(stripped)
              next unless match[2] == file_name
              algorithm = match[1].downcase
              hex = match[3].downcase
              return Found.new(algorithm, hex) if HEX_LENGTHS[hex.size]? == algorithm
              next
            end
            digest, _, name = stripped.partition(/\s+/)
            next unless digest.matches?(/\A[0-9a-fA-F]+\z/)
            algorithm = HEX_LENGTHS[digest.size]?
            next unless algorithm
            return Found.new(algorithm, digest.downcase) if name.lstrip('*') == file_name
          end
          nil
        end
      end
    end
  end
end
