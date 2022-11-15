require "../../host"

module Hotdish
  class LocalHost < Host
    module Parsers
      module Domifaddr
        def self.parse(text : String) : Array(HostTypes::GuestInterface)
          interfaces = [] of HostTypes::GuestInterface
          text.each_line do |line|
            fields = line.split
            next unless fields.size >= 4
            next if fields[0] == "Name" || fields[0].starts_with?("---")
            name = fields[0]
            mac = fields[1] == "-" ? nil : fields[1].downcase
            address = fields[3].partition("/")[0]
            if name == "-" && (last = interfaces.last?)
              interfaces[-1] = HostTypes::GuestInterface.new(last.name, last.mac, last.addresses + [address])
            else
              interfaces << HostTypes::GuestInterface.new(name, mac, [address])
            end
          end
          interfaces
        end
      end
    end
  end
end
