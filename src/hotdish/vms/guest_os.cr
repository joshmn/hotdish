require "../os_profiles"
require "../guest_net/keyfile"
require "../guest_net/scripts"
require "./errors"
require "./vm"
require "./images"
require "./netplan"
require "./vm_dns"

module Hotdish
  module VMs
    class UnsupportedOsError < Error
    end

    module GuestOs
      ISO_IMAGES = Set{"iso", "iso-arm64"}

      DEMOTE_CLOUD_INIT_NETPLAN = <<-'BASH'
        if [ -f /etc/netplan/50-cloud-init.yaml ]; then mv -f /etc/netplan/50-cloud-init.yaml /etc/netplan/50-cloud-init.yaml.hotdish-old; fi
        BASH

      def self.profile_for(vm : VM) : OsProfiles::Profile?
        image = Images.find?(vm.image_id)
        return unless image
        return if ISO_IMAGES.includes?(image.name)
        OsProfiles.for_image?(image.name) || OsProfiles.for_family?(image.family, image.version)
      end

      def self.label_for(vm : VM) : String
        if (image = Images.find?(vm.image_id)) && image.custom?
          return Images.label_for(image)
        end
        profile_for(vm).try(&.label) || (iso?(vm) ? "Installed from an ISO" : "Unknown")
      end

      def self.iso?(vm : VM) : Bool
        image = Images.find?(vm.image_id)
        !image.nil? && ISO_IMAGES.includes?(image.name)
      end

      def self.require!(vm : VM, what : String) : OsProfiles::Profile
        profile_for(vm) || raise UnsupportedOsError.new(refusal(vm, what))
      end

      def self.refusal(vm : VM, what : String) : String
        if iso?(vm)
          "#{vm.name} was installed from an ISO, so Hot Dish doesn't know how its network is set up and can't #{what}. Do it by hand from the Console"
        else
          "Hot Dish doesn't know which operating system #{vm.name} runs, so it can't #{what}. Do it by hand from the Console"
        end
      end

      def self.config_path(profile : OsProfiles::Profile) : String
        profile.network_manager? ? GuestNet::Keyfile.main_path : Netplan::PATH
      end

      def self.render_main(profile : OsProfiles::Profile, mac : String, addresses : Array(IpPool::Address), dns : Array(String)? = nil) : String
        addresses = VmDns.apply(addresses, dns)
        return Netplan.render_for(mac, addresses) unless profile.network_manager?
        v4 = addresses.reject(&.ipv6?)
        v6 = addresses.select(&.ipv6?)
        ipv6 = v6.first?.try do |first|
          GuestNet::Keyfile::V6.new(v6.map { |entry| GuestNet::Keyfile::Address.new(IPv6.normalize(entry.address), entry.prefix, IPv6.normalize(entry.gateway), true) }, IPv6.normalize(first.gateway), first.dns.map { |server| IPv6.normalize(server) })
        end
        primary = v4.find(&.is_primary) || v4.first?
        v4 = [primary] + v4.reject { |entry| entry.id == primary.id } if primary
        entries = v4.map { |entry| GuestNet::Keyfile::Address.new(IPv4.normalize(entry.address), entry.prefix, IPv4.normalize(entry.gateway), entry.on_link) }
        gateway = primary.try { |entry| IPv4.normalize(entry.gateway) } || ""
        dns = primary.try(&.dns.map { |server| IPv4.normalize(server) }) || [] of String
        GuestNet::Keyfile.main(mac, entries, gateway, dns, primary.try(&.on_link) || false, ipv6)
      rescue error : GuestNet::Error
        raise ValidationError.new(error.message.to_s)
      end

      def self.write_main(host : Host, vm : VM, profile : OsProfiles::Profile, addresses : Array(IpPool::Address), dns : Array(String)? = VmDns.for(vm.id)) : Nil
        content = render_main(profile, vm.mac, addresses, dns)
        host.exec(vm.name, ["/bin/bash", "-c", DEMOTE_CLOUD_INIT_NETPLAN], timeout: 20.seconds) unless profile.network_manager?
        host.write_file(vm.name, config_path(profile), content, 0o600)
      end

      def self.apply_command(profile : OsProfiles::Profile, vm : VM) : Array(String)
        if profile.network_manager?
          ["/bin/bash", "-c", GuestNet::Scripts::NM_ACTIVATE, "hotdish", vm.mac, GuestNet::Keyfile.main_uuid(vm.mac)]
        else
          ["netplan", "apply"]
        end
      end

      def self.apply_main(host : Host, vm : VM, profile : OsProfiles::Profile, timeout : Time::Span) : HostTypes::ExecResult
        host.exec(vm.name, apply_command(profile, vm), timeout: timeout)
      end

      def self.restore_network_kind(vm : VM) : String
        profile = profile_for(vm)
        return "none" unless profile
        profile.network_manager? ? OsProfiles::NETWORK_MANAGER : OsProfiles::NETPLAN
      end
    end
  end
end
