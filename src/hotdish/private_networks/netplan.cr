require "./repo"

module Hotdish
  module PrivateNetworks
    module Netplan
      def self.render(network : Network, address : String, mac : String) : String
        String.build do |io|
          io << "network:\n"
          io << "  version: 2\n"
          io << "  ethernets:\n"
          io << "    " << network.interface << ":\n"
          io << "      match:\n"
          io << "        macaddress: \"" << mac.downcase << "\"\n"
          io << "      set-name: " << network.interface << "\n"
          io << "      dhcp4: false\n"
          io << "      optional: true\n"
          io << "      addresses:\n"
          io << "        - \"" << address << "/" << network.prefix << "\"\n"
        end
      end
    end
  end
end
