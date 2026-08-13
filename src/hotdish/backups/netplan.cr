require "./backups"

module Hotdish
  module Backups
    module Netplan
      def self.render(network : HostTypes::NetworkSpec) : String
        entries = network.entries
        servers = entries.flat_map(&.dns).uniq
        String.build do |io|
          io << "network:\n"
          io << "  version: 2\n"
          io << "  ethernets:\n"
          io << "    hotdish0:\n"
          io << "      match:\n"
          io << "        macaddress: \"#{network.mac}\"\n"
          io << "      dhcp4: false\n"
          io << "      dhcp6: false\n"
          io << "      accept-ra: false\n" if network.uses_ipv6?
          io << "      addresses:\n"
          entries.each { |entry| io << "        - \"#{entry.address}/#{entry.prefix}\"\n" }
          io << "      routes:\n"
          entries.each do |entry|
            io << "        - to: default\n"
            io << "          via: \"#{entry.gateway}\"\n"
            io << "          on-link: true\n" if entry.ipv6? || entry.on_link
          end
          unless servers.empty?
            io << "      nameservers:\n"
            io << "        addresses: [#{servers.map { |server| "\"#{server}\"" }.join(", ")}]\n"
          end
        end
      end
    end
  end
end
