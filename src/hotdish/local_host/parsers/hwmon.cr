require "../../host"

module Hotdish
  class LocalHost < Host
    module Parsers
      module Hwmon
        def self.read(root : String) : Array(HostTypes::Temperature)
          readings = [] of HostTypes::Temperature
          chips = Dir.glob(File.join(root, "hwmon*")).sort.map do |directory|
            {directory, read_text(File.join(directory, "name")) || File.basename(directory)}
          end
          totals = chips.map(&.[1]).tally
          seen = Hash(String, Int32).new(0)
          chips.each do |(directory, name)|
            seen[name] += 1
            chip = totals[name] > 1 ? "#{name} #{seen[name]}" : name
            Dir.glob(File.join(directory, "temp*_input")).sort.each do |input|
              raw = read_text(input).try(&.to_i64?)
              next unless raw
              index = File.basename(input).lchop("temp").rchop("_input")
              label = read_text(File.join(directory, "temp#{index}_label")) || "temp#{index}"
              readings << HostTypes::Temperature.new("#{chip} #{label}", (raw / 1000.0).round(1), chip)
            end
          end
          readings
        end

        private def self.read_text(path : String) : String?
          File.read(path).strip.presence
        rescue File::Error
          nil
        end
      end
    end
  end
end
