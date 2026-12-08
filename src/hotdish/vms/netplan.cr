require "./errors"
require "./ipv4"
require "./ipv6"
require "./ip_pool"
require "../guest_net/routing"

module Hotdish
  module VMs
    module Netplan
      PATH            = "/etc/netplan/50-hotdish.yaml"
      CLOUD_INIT_PATH = "/etc/netplan/50-cloud-init.yaml"

      record Entry, address : String, prefix : Int32, gateway : String = "", on_link : Bool = false

      record Family, entries : Array(Entry), gateway : String, dns : Array(String), on_link : Bool

      def self.render(mac : String, address : String, prefix : Int32, gateway : String, dns : Array(String), on_link : Bool = false) : String
        render(mac, [Entry.new(address, prefix)], gateway, dns, on_link)
      end

      def self.render(mac : String, entries : Array(Entry), gateway : String, dns : Array(String), on_link : Bool = false) : String
        render(mac, entries, gateway, dns, on_link, nil)
      end

      def self.render(mac : String, entries : Array(Entry), gateway : String, dns : Array(String), on_link : Bool, ipv6 : Family?) : String
        raise ValidationError.new("#{mac.inspect} isn't a MAC address") unless mac.matches?(/\A([0-9a-f]{2}:){5}[0-9a-f]{2}\z/i)
        raise ValidationError.new("a VM needs at least one address") if entries.empty? && ipv6.nil?
        addresses = entries.map do |entry|
          raise ValidationError.new("prefix #{entry.prefix} is out of range, IPv4 prefixes run from 1 to 32") unless entry.prefix >= 1 && entry.prefix <= 32
          "#{IPv4.normalize(entry.address)}/#{entry.prefix}"
        end
        routes = [] of GuestNet::Routing::Entry
        servers = [] of String
        unless entries.empty?
          main_gateway = IPv4.normalize(gateway)
          entries.each do |entry|
            own = entry.gateway.empty? ? main_gateway : IPv4.normalize(entry.gateway)
            routes << GuestNet::Routing::Entry.new(IPv4.normalize(entry.address), entry.prefix, own, entry.gateway.empty? ? on_link : entry.on_link)
          end
          servers.concat(dns.map { |entry| IPv4.normalize(entry) })
        end
        if v6 = ipv6
          raise ValidationError.new("IPv6 needs at least one address") if v6.entries.empty?
          main6 = IPv6.normalize(v6.gateway)
          v6.entries.each do |entry|
            raise ValidationError.new("prefix #{entry.prefix} is out of range, IPv6 prefixes run from 1 to 128") unless entry.prefix >= 1 && entry.prefix <= 128
            addresses << "#{IPv6.normalize(entry.address)}/#{entry.prefix}"
            own = entry.gateway.empty? ? main6 : IPv6.normalize(entry.gateway)
            routes << GuestNet::Routing::Entry.new(IPv6.normalize(entry.address), entry.prefix, own, true)
          end
          servers.concat(v6.dns.map { |entry| IPv6.normalize(entry) })
        end
        servers.uniq!
        String.build do |io|
          io << "network:\n"
          io << "  version: 2\n"
          io << "  ethernets:\n"
          io << "    eth0:\n"
          io << "      match:\n"
          io << "        macaddress: \"" << mac.downcase << "\"\n"
          io << "      set-name: eth0\n"
          io << "      dhcp4: false\n"
          if ipv6
            io << "      dhcp6: false\n"
            io << "      accept-ra: false\n"
          end
          io << "      addresses:\n"
          addresses.each { |entry| io << "        - \"" << entry << "\"\n" }
          GuestNet::Routing.write_netplan(io, "      ", GuestNet::Routing.plan(routes))
          unless servers.empty?
            io << "      nameservers:\n"
            io << "        addresses:\n"
            servers.each { |server| io << "          - \"" << server << "\"\n" }
          end
        end
      end

      def self.render_for(mac : String, addresses : Array(IpPool::Address)) : String
        v4 = addresses.reject(&.ipv6?)
        v6 = addresses.select(&.ipv6?)
        family = v6.first?.try do |first|
          Family.new(v6.map { |entry| Entry.new(entry.address, entry.prefix, entry.gateway, true) }, first.gateway, first.dns, true)
        end
        primary = v4.find(&.is_primary) || v4.first?
        if primary
          v4 = [primary] + v4.reject { |entry| entry.id == primary.id }
          render(mac, v4.map { |entry| Entry.new(entry.address, entry.prefix, entry.gateway, entry.on_link) }, primary.gateway, primary.dns, primary.on_link, family)
        else
          render(mac, [] of Entry, "", [] of String, false, family)
        end
      end
    end
  end
end
