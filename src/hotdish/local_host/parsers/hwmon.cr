require "../../host"

module Hotdish
  class LocalHost < Host
    module Parsers
      module Hwmon
        def self.read(root : String) : Array(HostTypes::Temperature)
          readings = [] of HostTypes::Temperature
          Dir.glob(File.join(root, "hwmon*")).sort.each do |directory|
            chip = read_text(File.join(directory, "name")) || File.basename(directory)
            Dir.glob(File.join(directory, "temp*_input")).sort.each do |input|
              raw = read_text(input).try(&.to_i64?)
              next unless raw
              index = File.basename(input).lchop("temp").rchop("_input")
              label = read_text(File.join(directory, "temp#{index}_label")) || "temp#{index}"
              readings << HostTypes::Temperature.new("#{chip} #{label}", (raw / 1000.0).round(1))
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
