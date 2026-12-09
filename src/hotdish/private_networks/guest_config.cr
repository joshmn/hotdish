require "../os_profiles"
require "../guest_net/keyfile"
require "../guest_net/scripts"
require "./repo"
require "./netplan"

module Hotdish
  module PrivateNetworks
    module GuestConfig
      def self.path(profile : OsProfiles::Profile, network : Network) : String
        profile.network_manager? ? GuestNet::Keyfile.private_path(network.id) : network.netplan_path
      end

      def self.render(profile : OsProfiles::Profile, network : Network, address : String, mac : String) : String
        return Netplan.render(network, address, mac) unless profile.network_manager?
        GuestNet::Keyfile.private(network.id, mac, address, network.prefix, profile.firewalld?)
      end

      def self.write(host : Host, vm_name : String, profile : OsProfiles::Profile, network : Network, address : String, mac : String) : Nil
        host.write_file(vm_name, path(profile, network), render(profile, network, address, mac), 0o600)
      end

      def self.apply_command(profile : OsProfiles::Profile, network : Network) : Array(String)
        return ["netplan", "apply"] unless profile.network_manager?
        ["/bin/bash", "-c", GuestNet::Scripts::NM_PRIVATE_UP, "hotdish", GuestNet::Keyfile.private_id(network.id)]
      end

      def self.remove_command(profile : OsProfiles::Profile, network : Network) : Array(String)
        return ["rm", "-f", network.netplan_path] unless profile.network_manager?
        ["/bin/bash", "-c", GuestNet::Scripts::NM_PRIVATE_DOWN, "hotdish", GuestNet::Keyfile.private_id(network.id), path(profile, network)]
      end

      def self.reapply_after_remove?(profile : OsProfiles::Profile) : Bool
        profile.netplan?
      end

      def self.open_firewall_command(profile : OsProfiles::Profile, network : Network, mac : String) : Array(String)
        return ["/bin/sh", "-c", GuestNet::Scripts::FIREWALLD_TRUST, "hotdish", mac] if profile.firewalld?
        ["/bin/sh", "-c", GuestNet::Scripts::UFW_ALLOW, "hotdish", network.interface]
      end

      def self.close_firewall_command(profile : OsProfiles::Profile, network : Network) : Array(String)?
        return if profile.firewalld?
        ["/bin/sh", "-c", GuestNet::Scripts::UFW_DENY, "hotdish", network.interface]
      end

      def self.interface_label(profile : OsProfiles::Profile, network : Network) : String
        profile.network_manager? ? "the private network card" : network.interface
      end
    end
  end
end
