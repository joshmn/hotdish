module Hotdish
  module Web
    module Presenters
      module VMPresenter
        class Networking
          def load_network(page : VmPage, vm : Hotdish::VMs::VM) : Nil
            page.addresses = Hotdish::VMs::IpPool.addresses_for(vm.id)
            page.vlan = page.addresses.find(&.is_primary).try(&.vlan) || page.addresses.first?.try(&.vlan)
            same_vlan = page.addresses.empty? ? Hotdish::VMs::IpPool::VlanMatch.any : Hotdish::VMs::IpPool::VlanMatch.only(page.vlan)
            page.free_addresses = Listing.new.free_addresses(vm.host_id, same_vlan)[0]
            networks = Hotdish::PrivateNetworks::Repo.for_host(vm.host_id)
            by_id = networks.to_h { |network| {network.id, network} }
            memberships = Hotdish::PrivateNetworks::Repo.memberships(vm.id)
            names = memberships.empty? ? {} of Int64 => String : Hotdish::VMs::Repo.for_host(vm.host_id).to_h { |other| {other.id, other.name} }
            page.private_networks = memberships.map do |member|
              network = by_id[member.network_id]?
              peers = Hotdish::PrivateNetworks::Repo.members(member.network_id).reject { |other| other.vm_id == vm.id }.map do |other|
                PrivatePeer.new(names[other.vm_id]? || "unknown", other.address)
              end
              PrivateMembership.new(member.network_id, network.try(&.name) || "Private network #{member.network_id}", member.address, network.try(&.interface) || "", peers.sort_by(&.name))
            end
            joined = memberships.map(&.network_id).to_set
            page.private_choices = networks.reject { |network| joined.includes?(network.id) }.map do |network|
              PrivateChoice.new(network.id, network.name, network.host_id, network.cidr)
            end
          end

          def private_choices(host_id : Int64? = nil) : Array(PrivateChoice)
            networks = host_id ? Hotdish::PrivateNetworks::Repo.for_host(host_id) : Hotdish::PrivateNetworks::Repo.all
            networks.map { |network| PrivateChoice.new(network.id, network.name, network.host_id, network.cidr) }
          end

          def load_firewalls(page : VmPage, vm : Hotdish::VMs::VM) : Nil
            page.firewalls = Hotdish::Firewalls::Repo.all
            page.firewall_ids = Hotdish::Firewalls::Repo.for_vm(vm.id).map(&.id)
            page.firewall_rules = (Hotdish::Firewalls::Repo.rules_for(page.firewall_ids) || [] of Hotdish::Firewalls::Rule).uniq { |rule| rule.to_host }
            page.firewall_status, page.firewall_error = Hotdish::Firewalls::Service.status(vm.id)
          end
        end
      end
    end
  end
end
