require "./backups"

module Hotdish
  module Backups
    module Netplan
      def self.render(network : HostTypes::NetworkSpec) : String
        String.build do |io|
          io << "network:\n"
          io << "  version: 2\n"
          io << "  ethernets:\n"
          io << "    hotdish0:\n"
          io << "      match:\n"
          io << "        macaddress: \"#{network.mac}\"\n"
          io << "      dhcp4: false\n"
          io << "      dhcp6: false\n"
          io << "      addresses:\n"
          io << "        - \"#{network.address}/#{network.prefix}\"\n"
          io << "      routes:\n"
          io << "        - to: default\n"
          io << "          via: \"#{network.gateway}\"\n"
          unless network.dns.empty?
            io << "      nameservers:\n"
            io << "        addresses: [#{network.dns.map { |server| "\"#{server}\"" }.join(", ")}]\n"
          end
        end
      end
    end
  end
end
