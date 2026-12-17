module Hotdish
  module VMs
    module Commands
      class AddAddress
        def initialize(@vm : VM, @address : String?, @actor : Audit::Actor, @family : Int32? = nil)
        end

        def call : Int64
          family = @family
          address = @address
          vm = @vm
          Service.guarded(vm, @actor, "vm.add_ip", {"requested" => address.presence || "next free"}) do |current|
            host = Service.host_for(current)
            if pending = IpPool.reserved_for(current.id)
              raise Error.new(Reservations.refusal(current.name, pending.address))
            end
            ipv6 = (address.presence.try { |text| IPv6.family(text) } || family || 4) == 6
            held = IpPool.addresses_for(current.id)
            if held.empty?
              raise ValidationError.new("Hot Dish doesn't know which addresses #{current.name} already uses, so adding one from here would cut the others off. Add it inside #{current.name} instead")
            end
            if held.size >= Networking::MAX_ADDRESSES
              raise ValidationError.new("#{current.name} already has #{Networking::MAX_ADDRESSES} addresses, which is as many as a VM can have")
            end
            raise ValidationError.new(host.ipv6_update_message) if ipv6 && !host.ipv6?
            GuestNetwork.require!(current, "add an address")
            GuestOs.require!(current, "add an address")
            GuestAccess.new.ensure_agent!(host, current, "an address can't be added from here")
            fresh = if ipv6
                      IpPool.reserve_ipv6(host.id, current.id, address, IpPool.vlan_match_for(current.id))
                    else
                      IpPool.reserve(host.id, current.id, address, false, current.mac, IpPool.vlan_match_for(current.id))
                    end
            begin
              Service.enqueue_claimed("vm.add_ip", host, current.id, current.name, @actor, {"address" => fresh.address}) do |reporter|
                run_add_ip(host, current, fresh, @actor, reporter)
              end
            rescue error
              IpPool.release_address(fresh.id)
              raise error
            end
          end
        end

        private def run_add_ip(host : Host, vm : VM, fresh : IpPool::Address, actor : Audit::Actor, reporter : Jobs::Reporter) : Nil
          details = {"address" => fresh.address}
          begin
            held = IpPool.addresses_for(vm.id)
            GuestNetworkUpdate.new.route_ipv6(host, vm, fresh, reporter)
            reporter.phase("writing the network config")
            GuestNetworkUpdate.new.write_network(host, vm, held)
            reporter.phase("applying the network config")
            GuestNetworkUpdate.new.apply_network(host, vm, reporter)
            reporter.phase("waiting for #{fresh.address}")
            unless GuestNetworkUpdate.new.wait_for_address(host, vm.name, fresh.address)
              raise Error.new("#{vm.name} didn't show #{fresh.address} within #{Service.address_timeout.total_seconds.to_i} seconds")
            end
            reporter.phase("updating the traffic filter")
            host.set_ip_filter(vm.name, vm.mac, held.map(&.address))
            IpPool.mark_used(fresh.id)
          rescue error
            IpPool.release_address(fresh.id)
            GuestNetworkUpdate.new.restore_network(host, vm, IpPool.addresses_for(vm.id), reporter)
            Audit.record("vm.added_ip", actor, vm.name, details.merge({"error" => error.message.to_s}), Audit::Result::Failed)
            raise error
          end
          reporter.log("#{vm.name} now also uses #{fresh.address}")
          Repo.publish_state(vm.id)
          Audit.record("vm.added_ip", actor, vm.name, details)
        end
      end
    end
  end
end
