module Hotdish
  module VMs
    module Commands
      class RemoveAddress
        def initialize(@vm : VM, @address : String, @actor : Audit::Actor)
        end

        def call : Int64
          address = @address
          vm = @vm
          Service.guarded(vm, @actor, "vm.remove_ip", {"address" => address}) do |current|
            host = Service.host_for(current)
            wanted = IPv6.normalize_any(address) || raise ValidationError.new("#{address.strip.inspect} doesn't look like an IP address")
            held = IpPool.addresses_for(current.id)
            target = held.find { |entry| entry.address == wanted } || raise ValidationError.new("#{current.name} doesn't use #{wanted}")
            raise ValidationError.new("#{wanted} is #{current.name}'s main address. Change the main address instead") if target.is_primary
            raise Error.new("#{wanted} is still being set up. Wait for that job to finish") unless target.state == "used"
            GuestNetwork.require!(current, "remove an address")
            GuestOs.require!(current, "remove an address")
            GuestAccess.new.ensure_agent!(host, current, "an address can't be removed from here")
            Service.enqueue_claimed("vm.remove_ip", host, current.id, current.name, @actor, {"address" => wanted}) do |reporter|
              run_remove_ip(host, current, target, @actor, reporter)
            end
          end
        end

        private def run_remove_ip(host : Host, vm : VM, target : IpPool::Address, actor : Audit::Actor, reporter : Jobs::Reporter) : Nil
          details = {"address" => target.address}
          begin
            remaining = IpPool.addresses_for(vm.id).reject { |entry| entry.id == target.id }
            reporter.phase("writing the network config")
            GuestNetworkUpdate.new.write_network(host, vm, remaining)
            reporter.phase("applying the network config")
            GuestNetworkUpdate.new.apply_network(host, vm, reporter)
            reporter.phase("updating the traffic filter")
            host.set_ip_filter(vm.name, vm.mac, remaining.map(&.address))
            IpPool.release_address(target.id)
            reporter.log("#{vm.name} no longer uses #{target.address}")
            Repo.publish_state(vm.id)
            Audit.record("vm.removed_ip", actor, vm.name, details)
            Vlans.cleanup_unused(host.id, actor)
          rescue error
            GuestNetworkUpdate.new.restore_network(host, vm, IpPool.addresses_for(vm.id), reporter)
            Audit.record("vm.removed_ip", actor, vm.name, details.merge({"error" => error.message.to_s}), Audit::Result::Failed)
            raise error
          end
        end
      end
    end
  end
end
