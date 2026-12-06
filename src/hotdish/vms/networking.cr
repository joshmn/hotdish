require "./ip_pool"
require "./vm_dns"
require "../host"
require "../jobs/reporter"

module Hotdish
  module VMs
    module Networking
      def self.network_spec(bridge : String, mac : String, main : IpPool::Address, ipv6 : IpPool::Address?) : HostTypes::NetworkSpec
        extra = ipv6 && ipv6.id != main.id ? ipv6.to_spec : nil
        HostTypes::NetworkSpec.new(bridge, mac, main.address, main.prefix, main.gateway, main.dns, main.on_link, main.routed, extra)
      end

      def self.network_spec_for(vm_id : Int64, mac : String, bridge : String, host_id : Int64? = nil) : HostTypes::NetworkSpec?
        held = IpPool.addresses_for(vm_id)
        if host_id
          subnets = Hotdish.db.reader.query_all("SELECT id FROM subnets WHERE host_id = ?", host_id, as: Int64).to_set
          held = held.select { |entry| subnets.includes?(entry.subnet_id) }
        end
        held = VmDns.apply(held, VmDns.for(vm_id))
        main = held.find(&.is_primary) || held.find { |entry| !entry.ipv6? } || held.first?
        return nil unless main
        network_spec(bridge, mac, main, held.find { |entry| entry.ipv6? && entry.id != main.id })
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
