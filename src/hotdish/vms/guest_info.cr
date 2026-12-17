module Hotdish
  module VMs
    class GuestInfo
      def refresh_guest_info(vm : VM) : Nil
        host = Hosts.get?(vm.host_id)
        return unless host
        interfaces = host.guest_interfaces(vm.name)
        return if interfaces.empty?
        address = tailscale_address(interfaces)
        if address != vm.tailscale_ip
          Hotdish.db.writer.exec("UPDATE vms SET tailscale_ip = ?, updated_at = unixepoch() WHERE id = ?", address, vm.id)
          Repo.publish_state(vm.id)
        end
        record_tailscale_device(vm, address)
      rescue error : Host::Error
        Log.debug { "couldn't read #{vm.name}'s network interfaces: #{error.message}" }
      end

      private def record_tailscale_device(vm : VM, address : String?) : Nil
        return unless address
        client = Tailscale.client?
        return unless client
        device = client.devices.find { |candidate| candidate.addresses.includes?(address) }
        return unless device
        return if device.id == vm.tailscale_device_id
        Hotdish.db.writer.exec("UPDATE vms SET tailscale_device_id = ?, updated_at = unixepoch() WHERE id = ?", device.id, vm.id)
      rescue error
        Log.warn { "couldn't look up #{vm.name}'s Tailscale device: #{error.message}" }
      end

      def tailscale_address(interfaces : Array(HostTypes::GuestInterface)) : String?
        interface = interfaces.find { |candidate| candidate.name == "tailscale0" }
        return nil unless interface
        interface.addresses.map { |entry| IPv4.strip_prefix(entry) }.find { |entry| tailscale_ip?(entry) }
      end

      def tailscale_ip?(address : String) : Bool
        value = IPv4.parse?(address)
        !value.nil? && Service::TAILSCALE_RANGE.contains?(value)
      end
    end
  end
end
