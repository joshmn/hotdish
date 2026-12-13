require "../network"

module Hotdish
  module Remote
    class Installer
      class Network
        module Netplan
          def self.build(state : State, bridge : String = BRIDGE_NAME) : String
            io = IO::Memory.new
            io << "network:\n"
            io << "  version: 2\n"
            io << "  renderer: networkd\n"
            io << "  ethernets:\n"
            io << "    #{state.nic}:\n"
            io << "      dhcp4: false\n"
            io << "      dhcp6: false\n"
            io << "      accept-ra: false\n"
            io << "  bridges:\n"
            io << "    #{bridge}:\n"
            io << "      interfaces: [#{state.nic}]\n"
            io << "      macaddress: \"#{state.mac}\"\n"
            if state.dhcp4
              io << "      dhcp4: true\n"
              io << "      dhcp6: #{state.dhcp6}\n"
              io << "      dhcp-identifier: #{state.dhcp_identifier}\n" if state.dhcp_identifier
              write_addresses(io, state)
            else
              io << "      dhcp4: false\n"
              io << "      dhcp6: #{state.dhcp6}\n"
              write_addresses(io, state)
              io << "      nameservers:\n"
              io << "        addresses: [#{state.nameservers.join(", ")}]\n"
              io << "        search: [#{state.search.join(", ")}]\n" unless state.search.empty?
            end
            io << "      parameters:\n"
            io << "        stp: false\n"
            io << "        forward-delay: 0\n"
            io.to_s
          end

          private def self.write_addresses(io : IO, state : State) : Nil
            unless state.addresses.empty?
              io << "      addresses:\n"
              state.addresses.each { |address| io << "        - \"#{address}\"\n" }
            end
            return if state.routes.empty?
            io << "      routes:\n"
            state.routes.each do |route|
              io << "        - to: \"#{route.to}\"\n"
              io << "          via: \"#{route.via}\"\n"
              io << "          on-link: true\n" if route.on_link
              io << "          metric: #{route.metric}\n" if route.metric
            end
          end
        end
      end
    end
  end
end
