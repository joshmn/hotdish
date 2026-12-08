require "./backups"
require "../guest_net/routing"

module Hotdish
  module Backups
    module Netplan
      def self.render(network : HostTypes::NetworkSpec) : String
        entries = network.ordered
        servers = entries.flat_map(&.dns).uniq
        plan = GuestNet::Routing.plan(entries.map { |entry| GuestNet::Routing::Entry.new(entry.address, entry.prefix, entry.gateway, entry.on_link) })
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
          GuestNet::Routing.write_netplan(io, "      ", plan)
          unless servers.empty?
            io << "      nameservers:\n"
            io << "        addresses: [#{servers.map { |server| "\"#{server}\"" }.join(", ")}]\n"
          end
        end
      end
    end
  end
end
