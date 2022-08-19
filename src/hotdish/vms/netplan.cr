require "./errors"
require "./ipv4"

module Hotdish
  module VMs
    module Netplan
      PATH            = "/etc/netplan/50-hotdish.yaml"
      CLOUD_INIT_PATH = "/etc/netplan/50-cloud-init.yaml"

      def self.render(mac : String, address : String, prefix : Int32, gateway : String, dns : Array(String)) : String
        raise ValidationError.new("#{mac.inspect} isn't a MAC address") unless mac.matches?(/\A([0-9a-f]{2}:){5}[0-9a-f]{2}\z/i)
        raise ValidationError.new("prefix #{prefix} is out of range") unless prefix >= 1 && prefix <= 32
        ip = IPv4.normalize(address)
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
          io << "        - \"" << ip << '/' << prefix << "\"\n"
          io << "      routes:\n"
          io << "        - to: default\n"
          io << "          via: \"" << via << "\"\n"
          unless servers.empty?
            io << "      nameservers:\n"
            io << "        addresses:\n"
            servers.each { |server| io << "          - \"" << server << "\"\n" }
          end
        end
      end
    end
  end
end
