require "../host"
require "./ip_pool"

module Hotdish
  module VMs
    module Vlans
      def self.network_for(host : Host, network : HostTypes::NetworkSpec, vlan : Int32?, reporter : Jobs::Reporter) : HostTypes::NetworkSpec
        return network unless vlan
        reporter.phase("setting up vlan #{vlan} on #{host.name}")
        bridge = host.ensure_vlan_bridge(network.bridge, vlan)
        reporter.log("vlan #{vlan} goes through bridge #{bridge} on #{host.name}")
        network.copy_with(bridge: bridge)
      end
    end
  end
end
