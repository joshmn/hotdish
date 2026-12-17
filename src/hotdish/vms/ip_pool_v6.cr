require "./ip_pool"

module Hotdish
  module VMs
    module IpPool
      V6_LARGEST_PREFIX  =         32
      V6_SMALLEST_PREFIX =        124
      V6_RANDOM_FLOOR    = 0x100_u128
      V6_RANDOM_TRIES    =         64

      def self.add_ipv6_block(host_id : Int64, cidr : String, gateway : String, dns : Array(String), routed : Bool, actor : Audit::Actor, vlan : Int32? = nil, excluded : Array(String) = [] of String) : Int64
        Commands::AddIPv6Block.new(host_id, cidr, gateway, dns, routed, actor, vlan, excluded).call
      end

      def self.ipv6_blocks(host_id : Int64) : Array(Subnet)
        SubnetRepository.new.ipv6_blocks(host_id)
      end

      def self.ipv6_block?(host_id : Int64, same_vlan : VlanMatch = VlanMatch.any) : Bool
        SubnetRepository.new.ipv6_block?(host_id, same_vlan)
      end

      def self.ipv6_block_in?(conn : DB::Connection, host_id : Int64, same_vlan : VlanMatch = VlanMatch.any) : Bool
        SubnetRepository.new.ipv6_block_in?(conn, host_id, same_vlan)
      end

      def self.ipv6_room?(host_id : Int64, same_vlan : VlanMatch = VlanMatch.any) : Subnet?
        SubnetRepository.new.ipv6_room?(host_id, same_vlan)
      end

      def self.release_ipv6_reserved_on(conn : DB::Connection, host_id : Int64, vm_id : Int64) : Nil
        AddressRepository.new.release_ipv6_reserved_on(conn, host_id, vm_id)
      end

      def self.mark_reserved_used(vm_id : Int64) : Nil
        AddressRepository.new.mark_reserved_used(vm_id)
      end

      def self.ipv6_for(vm_id : Int64) : Address?
        AddressRepository.new.ipv6_for(vm_id)
      end

      def self.used_count(subnet_id : Int64) : Int32
        SubnetRepository.new.used_count(subnet_id)
      end

      def self.reserve_ipv6(host_id : Int64, vm_id : Int64, address : String? = nil, same_vlan : VlanMatch = VlanMatch.any, primary : Bool = false) : Address
        IPv6Allocator.new.reserve_ipv6(host_id, vm_id, address, same_vlan, primary)
      end

      def self.reserve_ipv6_in(conn : DB::Connection, host_id : Int64, vm_id : Int64, address : String? = nil, same_vlan : VlanMatch = VlanMatch.any, primary : Bool = false) : Address
        IPv6Allocator.new.reserve_ipv6_in(conn, host_id, vm_id, address, same_vlan, primary)
      end
    end
  end
end
