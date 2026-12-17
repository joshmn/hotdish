module Hotdish
  module PrivateNetworks
    class GuestAccess
      def clean_guest(host : Host, network : Network, vm : VMs::VM, reporter : Jobs::Reporter, apply : Bool) : Nil
        profile = VMs::GuestOs.profile_for(vm)
        unless profile
          reporter.log("Hot Dish can't change the network inside #{vm.name}, so remove its private address by hand")
          return
        end
        up = host.domain(vm.name).try(&.state.up?) || false
        unless up && host.agent_ping(vm.name)
          reporter.log("#{vm.name} isn't running or its guest agent isn't answering, so #{GuestConfig.path(profile, network)} stays in the VM")
          return
        end
        host.exec(vm.name, GuestConfig.remove_command(profile, network), timeout: 30.seconds)
        close_firewall(host, network, vm, profile, reporter)
        apply_private!(host, vm, profile, network) if apply && GuestConfig.reapply_after_remove?(profile)
      rescue error : Host::Error | Error
        reporter.log("couldn't clean up inside #{vm.name}: #{error.message}")
      end

      def open_firewall(host : Host, network : Network, vm : VMs::VM, profile : OsProfiles::Profile, mac : String, reporter : Jobs::Reporter) : Nil
        label = GuestConfig.interface_label(profile, network)
        result = host.exec(vm.name, GuestConfig.open_firewall_command(profile, network, mac), timeout: 30.seconds)
        if result.success?
          reporter.log("opened the firewall on #{vm.name} for #{label}") if result.stdout.includes?("allowed")
        else
          reporter.log("couldn't open the firewall on #{vm.name} for #{label}: #{result.stderr.strip.presence || "exit #{result.exit_code}"}")
        end
      rescue error : Host::Error
        reporter.log("couldn't open the firewall on #{vm.name} for #{network.interface}: #{error.message}")
      end

      private def close_firewall(host : Host, network : Network, vm : VMs::VM, profile : OsProfiles::Profile, reporter : Jobs::Reporter) : Nil
        command = GuestConfig.close_firewall_command(profile, network)
        return unless command
        host.exec(vm.name, command, timeout: 30.seconds)
      rescue error : Host::Error
        reporter.log("couldn't remove the firewall rule for #{network.interface} on #{vm.name}: #{error.message}")
      end

      def apply_private!(host : Host, vm : VMs::VM, profile : OsProfiles::Profile, network : Network) : Nil
        result = host.exec(vm.name, GuestConfig.apply_command(profile, network), timeout: Service::APPLY_TIMEOUT)
        return if result.success?
        reason = result.timed_out ? "it timed out" : (result.stderr.strip.presence || "exit #{result.exit_code}")
        tool = profile.network_manager? ? "NetworkManager" : "netplan apply"
        raise Error.new("#{tool} failed on #{vm.name}: #{reason}")
      end
    end
  end
end
