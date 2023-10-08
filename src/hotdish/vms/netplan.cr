require "./errors"
require "./ipv4"
require "./ip_pool"

module Hotdish
  module VMs
    module Netplan
      PATH            = "/etc/netplan/50-hotdish.yaml"
      CLOUD_INIT_PATH = "/etc/netplan/50-cloud-init.yaml"

      record Entry, address : String, prefix : Int32

      def self.render(mac : String, address : String, prefix : Int32, gateway : String, dns : Array(String), on_link : Bool = false) : String
        render(mac, [Entry.new(address, prefix)], gateway, dns, on_link)
      end

      def self.render(mac : String, entries : Array(Entry), gateway : String, dns : Array(String), on_link : Bool = false) : String
        raise ValidationError.new("#{mac.inspect} isn't a MAC address") unless mac.matches?(/\A([0-9a-f]{2}:){5}[0-9a-f]{2}\z/i)
        raise ValidationError.new("a VM needs at least one address") if entries.empty?
        addresses = entries.map do |entry|
          raise ValidationError.new("prefix #{entry.prefix} is out of range, IPv4 prefixes run from 1 to 32") unless entry.prefix >= 1 && entry.prefix <= 32
          "#{IPv4.normalize(entry.address)}/#{entry.prefix}"
        end
        via = IPv4.normalize(gateway)
        servers = dns.map { |entry| IPv4.normalize(entry) }
        String.build do |io|
          io << "network:\n"
          io << "  version: 2\n"
          io << "  ethernets:\n"
          io << "    eth0:\n"
          io << "      match:\n"
          io << "        macaddress: \"" << mac.downcase << "\"\n"
          io << "      set-name: eth0\n"
          io << "      dhcp4: false\n"
          io << "      addresses:\n"
          addresses.each { |entry| io << "        - \"" << entry << "\"\n" }
          io << "      routes:\n"
          io << "        - to: default\n"
          io << "          via: \"" << via << "\"\n"
          io << "          on-link: true\n" if on_link
          unless servers.empty?
            io << "      nameservers:\n"
            io << "        addresses:\n"
            servers.each { |server| io << "          - \"" << server << "\"\n" }
          end
        end
      end

      def self.render_for(mac : String, addresses : Array(IpPool::Address)) : String
        primary = addresses.find(&.is_primary) || addresses.first
        render(mac, addresses.map { |entry| Entry.new(entry.address, entry.prefix) }, primary.gateway, primary.dns, primary.on_link)
      end
    end
  end
end
