require "../../host"

module Hotdish
  class LocalHost < Host
    module Parsers
      module Mdstat
        ACTIONS = {"resync" => "resyncing", "recovery" => "recovering", "reshape" => "reshaping", "check" => "checking"}

        def self.parse(text : String) : Array(HostTypes::RaidArray)
          arrays = [] of HostTypes::RaidArray
          text.split(/\n\s*\n/).each do |block|
            lines = block.lines
            header_index = lines.index { |line| line.matches?(/\Amd\w+\s*:/) }
            next unless header_index
            name, _, rest = lines[header_index].partition(":")
            words = rest.split
            failed = words.any?(&.includes?("(F)"))
            details = lines[(header_index + 1)..].join("\n")
            health = details.match(/\[\d+\/\d+\]\s*\[([U_]+)\]/)
            missing = health ? health[1].includes?('_') : false
            state = words.first? || "unknown"
            if action = details.match(/\b(resync|recovery|reshape|check)\s*=/)
              state = ACTIONS[action[1]]
            end
            arrays << HostTypes::RaidArray.new(name.strip, state, missing || failed)
          end
          arrays
        end
      end
    end
  end
end
