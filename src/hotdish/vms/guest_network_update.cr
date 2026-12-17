module Hotdish
  module VMs
    class GuestNetworkUpdate
      def apply_network(host : Host, vm : VM, reporter : Jobs::Reporter) : Nil
        profile = GuestOs.require!(vm, "apply a network change")
        result = GuestOs.apply_main(host, vm, profile, Service.netplan_timeout)
        return if result.timed_out || result.success?
        tool = profile.network_manager? ? "NetworkManager" : "netplan apply"
        raise Error.new("#{tool} failed on #{vm.name}: #{result.stderr.strip.presence || "exit #{result.exit_code}"}")
      rescue error : Host::Error
        reporter.log("the VM dropped the connection while applying the network change, which is expected: #{error.message}")
      end

      def wait_for_address(host : Host, name : String, address : String) : Bool
        deadline = Time.instant + Service.address_timeout
        loop do
          interfaces = begin
            host.guest_interfaces(name)
          rescue Host::Error
            [] of HostTypes::GuestInterface
          end
          wanted = IPv6.normalize_any(address) || address
          return true if interfaces.any? { |interface| interface.addresses.any? { |entry| IPv6.normalize_any(IPv4.strip_prefix(entry)) == wanted } }
          return false if Time.instant >= deadline
          sleep Service.poll_interval
        end
      end

      def write_network(host : Host, vm : VM, addresses : Array(IpPool::Address)) : Nil
        GuestOs.write_main(host, vm, GuestOs.require!(vm, "write its network settings"), addresses)
      end

      def restore_network(host : Host, vm : VM, addresses : Array(IpPool::Address), reporter : Jobs::Reporter) : Nil
        return if addresses.empty?
        profile = GuestOs.require!(vm, "put its network settings back")
        host.write_file(vm.name, GuestOs.config_path(profile), GuestOs.render_main(profile, vm.mac, addresses, VmDns.for(vm.id)), 0o600)
        host.set_ip_filter(vm.name, vm.mac, addresses.map(&.address))
        apply_network(host, vm, reporter)
        reporter.log("restored the previous network config on #{vm.name}")
      rescue error
        reporter.log("couldn't restore the previous network config: #{error.message}")
      end

      def route_ipv6(host : Host, vm : VM, fresh : IpPool::Address, reporter : Jobs::Reporter) : Nil
        return unless fresh.ipv6? && fresh.routed
        reporter.phase("routing #{fresh.address} to #{vm.name} on #{host.name}")
        host.prepare_ipv6(vm_bridge(host, vm), [fresh.address])
      end

      def vm_bridge(host : Host, vm : VM) : String
        vlan = IpPool.address_for(vm.id).try(&.vlan)
        vlan ? "hdbr#{vlan}" : Service.bridge_for(host)
      end

      def finish_extras(host : Host, vm : VM, network : HostTypes::NetworkSpec, reporter : Jobs::Reporter, cloud_init : Bool) : Nil
        return if network.extra.empty?
        current_agent = begin
          host.supports?(Networking::EXTRAS_FEATURE)
        rescue Host::Error
          false
        end
        profile = GuestOs.profile_for(vm)
        unless current_agent
          reporter.phase("letting the extra addresses through the traffic filter")
          host.set_ip_filter(vm.name, network.mac, network.addresses)
        end
        needs_guest = !current_agent || (cloud_init && profile.try(&.network_manager?) && Networking.policy_routing?(network))
        return unless needs_guest
        words = network.extra.map { |entry| "#{entry.address}/#{entry.prefix}" }.join(", ")
        unless profile
          reporter.log("Hot Dish doesn't know how #{vm.name} sets up its network, so it couldn't write the extra addresses into it. Set #{words} from its Console")
          return
        end
        reporter.phase("writing the extra addresses into #{vm.name}")
        begin
          GuestOs.write_main(host, vm, profile, IpPool.addresses_for(vm.id))
        rescue error : Error | Host::Error
          reporter.log("couldn't write the extra addresses into #{vm.name}: #{error.message}. Set #{words} from its Console")
          return
        end
        begin
          result = GuestOs.apply_main(host, vm, profile, Service.netplan_timeout)
          if result.timed_out || result.success?
            reporter.log("wrote #{words} into #{vm.name}'s network settings")
          else
            reporter.log("#{vm.name} didn't take its new network settings (#{result.stderr.strip.presence || "exit #{result.exit_code}"}). Set #{words} from its Console")
          end
        rescue error : Host::Error
          reporter.log("the VM dropped the connection while applying its network settings, which is expected: #{error.message}")
        end
      end

      def restore_extra_networking(host : Host, vm : VM, reporter : Jobs::Reporter) : Array(String)
        warnings = [] of String
        held = IpPool.addresses_for(vm.id).select { |entry| entry.state == "used" }
        extras = Networking.split(held).try(&.[2]) || [] of IpPool::Address
        memberships = PrivateNetworks::Repo.memberships(vm.id)
        return warnings if extras.empty? && memberships.empty?

        wrote = false
        unless extras.empty?
          reporter.phase("adding the extra addresses back")
          begin
            write_network(host, vm, held)
            wrote = true
          rescue error
            warnings << "couldn't write the network config for the extra addresses: #{error.message}"
          end
        end

        memberships.each do |member|
          network = PrivateNetworks::Repo.find?(member.network_id)
          next unless network
          reporter.phase("putting #{vm.name} back on #{network.name}")
          begin
            host.ensure_private_network(network.key)
            host.attach_private_nic(vm.name, network.key, member.mac)
            profile = GuestOs.require!(vm, "put it back on its private networks")
            PrivateNetworks::GuestConfig.write(host, vm.name, profile, network, member.address, member.mac)
            wrote = true
          rescue error
            warnings << "couldn't put #{vm.name} back on #{network.name}: #{error.message}"
          end
        end

        if wrote
          reporter.phase("applying the network config")
          begin
            apply_network(host, vm, reporter)
          rescue error
            warnings << error.message.to_s
          end
          extras.each do |entry|
            warnings << "#{vm.name} didn't show #{entry.address} after the reinstall" unless wait_for_address(host, vm.name, entry.address)
          end
        end

        unless extras.empty?
          begin
            host.set_ip_filter(vm.name, vm.mac, held.map(&.address))
          rescue error
            warnings << "couldn't update the traffic filter for the extra addresses: #{error.message}"
          end
        end

        warnings.each { |warning| reporter.log(warning) }
        warnings
      end
    end
  end
end
