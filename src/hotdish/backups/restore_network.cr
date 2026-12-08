require "../guest_net/keyfile"
require "./backups"

module Hotdish
  module Backups
    module RestoreNetwork
      def self.keyfile(network : HostTypes::NetworkSpec) : String
        v4 = network.entries.reject(&.ipv6?)
        v6 = network.entries.select(&.ipv6?)
        ipv6 = v6.first?.try do |first|
          GuestNet::Keyfile::V6.new(v6.map { |entry| GuestNet::Keyfile::Address.new(entry.address, entry.prefix, entry.gateway, true) }, first.gateway, first.dns)
        end
        primary = v4.first?
        addresses = v4.map { |entry| GuestNet::Keyfile::Address.new(entry.address, entry.prefix, entry.gateway, entry.on_link) }
        GuestNet::Keyfile.main(network.mac, addresses, primary.try(&.gateway) || "", primary.try(&.dns) || [] of String, primary.try(&.on_link) || false, ipv6)
      end
    end
  end
end
