module Hotdish
  module PrivateNetworks
    class JoinRecovery
      def settle_join(vm : VMs::VM, job : Jobs::Job, reporter : Jobs::Reporter) : Nil
        params = JSON.parse(job.params)
        mac = params["mac"]?.try(&.as_s?) || return
        network = params["network_id"]?.try(&.as_s?).try(&.to_i64?).try { |id| Repo.find?(id) } || return
        return if Repo.member?(network.id, vm.id)
        host = Hosts.get(job.host_id)
        return unless (host.domain(vm.name).try(&.macs) || [] of String).any? { |card| card.downcase == mac.downcase }
        rollback(host, network, vm, mac, attached: true, written: true)
        reporter.log("#{vm.name} never finished joining #{network.name}, so Hot Dish took the network card off again. Add it again to retry")
      rescue error : Host::Error
        reporter.log("couldn't check #{vm.name} for a leftover network card: #{error.message}")
      end

      def rollback(host : Host, network : Network, vm : VMs::VM, mac : String, attached : Bool, written : Bool) : Nil
        if written
          profile = VMs::GuestOs.profile_for(vm)
          begin
            host.exec(vm.name, profile ? GuestConfig.remove_command(profile, network) : ["rm", "-f", network.netplan_path], timeout: 30.seconds)
          rescue error
            Log.warn { "couldn't remove the private network settings from #{vm.name}: #{error.message}" }
          end
        end
        return unless attached
        begin
          host.detach_private_nic(vm.name, mac)
        rescue error
          Log.warn { "couldn't detach the private card from #{vm.name}: #{error.message}" }
        end
      end
    end
  end
end
