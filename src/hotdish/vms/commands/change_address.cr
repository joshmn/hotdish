module Hotdish
  module VMs
    module Commands
      class ChangeAddress
        def initialize(@vm : VM, @address : String?, @actor : Audit::Actor, @family : Int32? = nil)
        end

        def call : Int64
          family = @family
          address = @address
          vm = @vm
          details = {"requested" => address.presence || "next free"}
          Service.guarded(vm, @actor, "vm.change_ip", details) do |current|
            host = Service.host_for(current)
            main = IpPool.address_for(current.id) || raise Error.new("#{current.name} has no address in the IP pool, so there's nothing to change")
            wanted_family = address.presence.try { |text| IPv6.family(text) } || family || main.family
            old = if wanted_family == main.family
                    main
                  elsif lead = IpPool.lead_for(current.id, wanted_family)
                    lead
                  elsif wanted_family == 6
                    raise ValidationError.new("#{current.name} has no IPv6 address yet. Add one instead")
                  else
                    raise ValidationError.new("#{current.name} has no IPv4 address yet. Add one instead")
                  end
            if pending = IpPool.reserved_for(current.id)
              raise Error.new(Reservations.refusal(current.name, pending.address))
            end
            if address && IPv6.normalize_any(address) == old.address
              raise ValidationError.new("#{current.name} already uses #{old.address}")
            end
            raise ValidationError.new(host.ipv6_update_message) if old.ipv6? && !host.ipv6?
            GuestNetwork.require!(current, "change its address")
            GuestOs.require!(current, "change its address")
            GuestAccess.new.ensure_agent!(host, current, "the address can't be changed from here")
            fresh = if old.ipv6?
                      IpPool.reserve_ipv6(host.id, current.id, address, IpPool::VlanMatch.only(old.vlan))
                    else
                      IpPool.reserve(host.id, current.id, address, false, current.mac, IpPool::VlanMatch.only(old.vlan))
                    end
            params = {"from" => old.address, "to" => fresh.address}
            begin
              Service.enqueue_claimed("vm.change_ip", host, current.id, current.name, @actor, params) do |reporter|
                run_change_ip(host, current, old, fresh, @actor, reporter)
              end
            rescue error
              IpPool.release_address(fresh.id)
              raise error
            end
          end
        end

        private def run_change_ip(host : Host, vm : VM, old : IpPool::Address, fresh : IpPool::Address, actor : Audit::Actor, reporter : Jobs::Reporter) : Nil
          details = {"from" => old.address, "to" => fresh.address}
          begin
            reporter.phase("writing the network config")
            extras = IpPool.addresses_for(vm.id).reject { |entry| entry.id == old.id || entry.id == fresh.id }
            GuestNetworkUpdate.new.route_ipv6(host, vm, fresh, reporter)
            GuestNetworkUpdate.new.write_network(host, vm, [fresh] + extras)
            reporter.phase("applying the network config")
            GuestNetworkUpdate.new.apply_network(host, vm, reporter)
            reporter.phase("waiting for #{fresh.address}")
            unless GuestNetworkUpdate.new.wait_for_address(host, vm.name, fresh.address)
              raise Error.new("#{vm.name} didn't show #{fresh.address} within #{Service.address_timeout.total_seconds.to_i} seconds")
            end
            reporter.phase("updating the traffic filter")
            host.set_ip_filter(vm.name, vm.mac, ([fresh] + extras).map(&.address))
            IpPool.complete_change(old.id, fresh.id, vm.id)
          rescue error
            IpPool.release_address(fresh.id)
            GuestNetworkUpdate.new.restore_network(host, vm, IpPool.addresses_for(vm.id), reporter)
            Audit.record("vm.changed_ip", actor, vm.name, details.merge({"error" => error.message.to_s}), Audit::Result::Failed)
            raise error
          end
          reporter.log("#{vm.name} now uses #{fresh.address}, and #{old.address} is released")
          Repo.publish_state(vm.id)
          Audit.record("vm.changed_ip", actor, vm.name, details)
          Vlans.cleanup_unused(host.id, actor)
        end
      end
    end
  end
end
