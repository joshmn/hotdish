require "./ip_pool"
require "./vm_dns"
require "../host"
require "../jobs/reporter"
require "../guest_net/routing"

module Hotdish
  module VMs
    module Networking
      EXTRAS_FEATURE = "network_extras"
      MAX_ADDRESSES  = 64

      def self.network_spec(bridge : String, mac : String, main : IpPool::Address, ipv6 : IpPool::Address?, extras : Array(IpPool::Address) = [] of IpPool::Address) : HostTypes::NetworkSpec
        lead6 = ipv6 && ipv6.id != main.id ? ipv6.to_spec : nil
        rest = extras.reject { |entry| entry.id == main.id || entry.id == ipv6.try(&.id) }.map(&.to_spec)
        HostTypes::NetworkSpec.new(bridge, mac, main.address, main.prefix, main.gateway, main.dns, main.on_link, main.routed, lead6, rest)
      end

      def self.split(held : Array(IpPool::Address)) : {IpPool::Address, IpPool::Address?, Array(IpPool::Address)}?
        main = held.find(&.is_primary) || held.find { |entry| !entry.ipv6? } || held.first?
        return nil unless main
        lead6 = held.find { |entry| entry.ipv6? && entry.id != main.id }
        extras = held.reject { |entry| entry.id == main.id || entry.id == lead6.try(&.id) }
        v4 = extras.reject(&.ipv6?)
        v6 = extras.select(&.ipv6?)
        {main, lead6, v4 + v6}
      end

      def self.network_spec_for(vm_id : Int64, mac : String, bridge : String, host_id : Int64? = nil) : HostTypes::NetworkSpec?
        held = IpPool.addresses_for(vm_id)
        if host_id
          subnets = Hotdish.db.reader.query_all("SELECT id FROM subnets WHERE host_id = ?", host_id, as: Int64).to_set
          held = held.select { |entry| subnets.includes?(entry.subnet_id) }
        end
        held = VmDns.apply(held, VmDns.for(vm_id))
        parts = split(held) || return nil
        network_spec(bridge, mac, parts[0], parts[1], parts[2])
      end

      def self.policy_routing?(network : HostTypes::NetworkSpec) : Bool
        entries = network.ordered.map { |entry| GuestNet::Routing::Entry.new(entry.address, entry.prefix, entry.gateway, entry.on_link) }
        GuestNet::Routing.plan(entries).policy?
      end

      def self.prepare_ipv6(host : Host, network : HostTypes::NetworkSpec, reporter : Jobs::Reporter) : Nil
        routed = network.routed_ipv6
        return if routed.empty?
        reporter.phase("routing IPv6 to the VM on #{host.name}")
        host.prepare_ipv6(network.bridge, routed)
      end
    end
  end
end
