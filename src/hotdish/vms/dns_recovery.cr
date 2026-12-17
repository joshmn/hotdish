module Hotdish
  module VMs
    class DnsRecovery
      def settle_dns(vm : VM, job : Jobs::Job, reporter : Jobs::Reporter) : Nil
        return unless Jobs.phases(job.id).any?
        return unless GuestNetwork.managed?(vm.id) && GuestOs.profile_for(vm)
        host = Hosts.get(job.host_id)
        unless host.domain(vm.name).try(&.state.up?) && host.agent_ping(vm.name)
          reporter.log("#{vm.name} isn't running or its guest agent isn't answering, so its DNS servers may not match what Hot Dish has on record. Set them again once it's running")
          return
        end
        GuestNetworkUpdate.new.restore_network(host, vm, IpPool.addresses_for(vm.id), reporter)
      rescue error : Host::Error
        reporter.log("couldn't check #{vm.name}'s network settings: #{error.message}")
      end
    end
  end
end
