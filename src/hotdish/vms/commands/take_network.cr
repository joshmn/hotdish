module Hotdish
  module VMs
    module Commands
      class TakeNetwork
        def initialize(@vm : VM, @actor : Audit::Actor)
        end

        def call : Int64
          vm = @vm
          Service.guarded(vm, @actor, "vm.take_network_requested") do |current|
            raise ValidationError.new("Hot Dish already runs #{current.name}'s network settings") if GuestNetwork.managed?(current.id)
            GuestOs.require!(current, "take over its network settings")
            host = Service.host_for(current)
            GuestAccess.new.ensure_agent!(host, current, "Hot Dish can't take over its network settings")
            refuse_other_networks!(host, current)
            Service.enqueue_claimed("vm.take_network", host, current.id, current.name, @actor, {} of String => String) do |reporter|
              run_take_network(host, current, @actor, reporter)
            end
          end
        end

        private def refuse_other_networks!(host : Host, vm : VM) : Nil
          own = PrivateNetworks::Repo.memberships(vm.id).map(&.mac.downcase)
          cards = (host.domain(vm.name).try(&.macs) || [] of String).map(&.downcase).reject { |mac| own.includes?(mac) }
          if cards.size > 1
            raise ValidationError.new("#{vm.name} has #{cards.size} network cards, and Hot Dish would only write settings for the main one. Leave its network settings as they are")
          end
          known = IpPool.addresses_for(vm.id).compact_map { |entry| IPv6.normalize_any(entry.address) }
          extra = host.guest_interfaces(vm.name).select { |interface| interface.mac.try(&.downcase) == vm.mac.downcase }
            .flat_map(&.addresses).compact_map { |entry| IPv6.normalize_any(IPv4.strip_prefix(entry)) }
            .reject { |entry| IPv6.link_local?(entry) || known.includes?(entry) }
          return if extra.empty?
          raise ValidationError.new("#{vm.name} also uses #{extra.join(", ")}, which Hot Dish doesn't have on record and would cut off. Leave its network settings as they are, or remove #{extra.size == 1 ? "that address" : "those addresses"} inside it first")
        end

        private def run_take_network(host : Host, vm : VM, actor : Audit::Actor, reporter : Jobs::Reporter) : Nil
          SwitchGuestNetwork.new.switch_network(host, vm, IpPool.addresses_for(vm.id), reporter)
          GuestNetwork.take(vm.id)
          GuestProtection.new.protect(host, vm, reporter)
          Firewalls::Service.after_create(vm.id, reporter)
          Audit.record("vm.take_network", actor, vm.name)
          reporter.log("hot dish runs #{vm.name}'s network settings now")
        rescue error
          Audit.record("vm.take_network", actor, vm.name, {"error" => error.message.to_s}, Audit::Result::Failed)
          raise error
        end
      end
    end
  end
end
