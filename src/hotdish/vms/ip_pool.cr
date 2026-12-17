require "./ip_pool/vlan_match"
require "./ip_pool/address"
require "./ip_pool/subnet"
require "./commands/add_subnet"
require "./commands/add_addresses"
require "./commands/add_ipv6_block"
require "./commands/remove_subnet"
require "./commands/remove_pool_address"
require "./inputs/address_list"
require "./pool_validation"
require "./subnet_repository"
require "./address_repository"
require "./ipv4_allocator"
require "./ipv6_allocator"

require "json"
require "./errors"
require "./ipv4"
require "./ipv6"
require "./vlans"

module Hotdish
  module VMs
    module IpPool
      MAX_HOSTS_PREFIX =   20
      MIN_HOSTS_PREFIX =   30
      MAX_LIST_SIZE    = 4096
      MAC_PATTERN      = /\A([0-9a-f]{2}:){5}[0-9a-f]{2}\z/i
      VLAN_RANGE       = 1..4094

      record ParsedInput, blocks : Array(IPv4::Cidr), addresses : Array(UInt32)

      ADDRESS_SELECT = <<-SQL
        SELECT i.id, i.subnet_id, i.address, i.state, i.vm_id, COALESCE(s.prefix, 32), s.gateway, s.dns, s.on_link, i.provider_mac, i.is_primary, s.vlan, s.family, s.routed
        FROM ips i JOIN subnets s ON s.id = i.subnet_id
        SQL

      RELEASE_VM_SQL = "UPDATE ips SET state = 'free', vm_id = NULL, is_primary = 0, updated_at = unixepoch() WHERE vm_id = ? AND state IN ('reserved', 'used')"

      RELEASE_ADDRESS_SQL = "UPDATE ips SET state = 'free', vm_id = NULL, is_primary = 0, updated_at = unixepoch() WHERE id = ? AND state IN ('reserved', 'used')"

      DROP_FREE_V6_SQL = "DELETE FROM ips WHERE state = 'free' AND subnet_id IN (SELECT id FROM subnets WHERE family = 6)"

      def self.add_subnet(host_id : Int64, cidr : String, gateway : String, dns : Array(String), excluded : Array(String), actor : Audit::Actor, vlan : Int32? = nil) : Int64
        Commands::AddSubnet.new(host_id, cidr, gateway, dns, excluded, actor, vlan).call
      end

      def self.add_addresses(host_id : Int64, input : String, gateway : String, dns : Array(String), provider_macs : Hash(String, String), actor : Audit::Actor, vlan : Int32? = nil) : Int64
        Commands::AddAddresses.new(host_id, input, gateway, dns, provider_macs, actor, vlan).call
      end

      def self.parse_input(input : String) : ParsedInput
        Inputs::AddressList.new.parse_input(input)
      end

      def self.derive_prefix(addresses : Array(UInt32), gateway : UInt32) : {Int32, Bool}
        Inputs::AddressList.new.derive_prefix(addresses, gateway)
      end

      def self.subnets(host_id : Int64? = nil) : Array(Subnet)
        SubnetRepository.new.subnets(host_id)
      end

      def self.find_subnet?(id : Int64) : Subnet?
        SubnetRepository.new.find_subnet?(id)
      end

      def self.remove_subnet(id : Int64, actor : Audit::Actor) : Nil
        Commands::RemoveSubnet.new(id, actor).call
      end

      def self.remove_address(address_id : Int64, actor : Audit::Actor) : Nil
        Commands::RemovePoolAddress.new(address_id, actor).call
      end

      def self.addresses(subnet_id : Int64) : Array(Address)
        AddressRepository.new.addresses(subnet_id)
      end

      def self.addresses_for(vm_id : Int64) : Array(Address)
        AddressRepository.new.addresses_for(vm_id)
      end

      def self.address_for(vm_id : Int64) : Address?
        AddressRepository.new.address_for(vm_id)
      end

      def self.find_by_id?(id : Int64) : Address?
        AddressRepository.new.find_by_id?(id)
      end

      def self.reserved_for(vm_id : Int64) : Address?
        AddressRepository.new.reserved_for(vm_id)
      end

      def self.find_address?(host_id : Int64, address : String) : Address?
        AddressRepository.new.find_address?(host_id, address)
      end

      def self.reserve(host_id : Int64, vm_id : Int64, address : String? = nil, primary : Bool = true, vm_mac : String? = nil, same_vlan : VlanMatch = VlanMatch.any) : Address
        IPv4Allocator.new.reserve(host_id, vm_id, address, primary, vm_mac, same_vlan)
      end

      def self.reserve_in(conn : DB::Connection, host_id : Int64, vm_id : Int64, address : String? = nil, primary : Bool = true, vm_mac : String? = nil, same_vlan : VlanMatch = VlanMatch.any) : Address
        IPv4Allocator.new.reserve_in(conn, host_id, vm_id, address, primary, vm_mac, same_vlan)
      end

      def self.pick(conn : DB::Connection, host_id : Int64, address : String? = nil, vm_mac : String? = nil, same_vlan : VlanMatch = VlanMatch.any, exclude : Array(String) = [] of String) : {Int64, String?}
        IPv4Allocator.new.pick(conn, host_id, address, vm_mac, same_vlan, exclude)
      end

      def self.parse_vlan(value : String?) : Int32?
        PoolValidation.new.parse_vlan(value)
      end

      def self.vlan_match_for(vm_id : Int64) : VlanMatch
        AddressRepository.new.vlan_match_for(vm_id)
      end

      def self.vlan_label(vlan : Int32?) : String
        AddressRepository.new.vlan_label(vlan)
      end

      def self.assign(conn : DB::Connection, row_id : Int64, vm_id : Int64, primary : Bool) : Address
        AddressRepository.new.assign(conn, row_id, vm_id, primary)
      end

      def self.mark_used(address_id : Int64) : Nil
        AddressRepository.new.mark_used(address_id)
      end

      def self.release(vm_id : Int64) : Nil
        AddressRepository.new.release(vm_id)
      end

      def self.release_in(conn : DB::Connection, vm_id : Int64) : Nil
        AddressRepository.new.release_in(conn, vm_id)
      end

      def self.release_address(address_id : Int64) : Nil
        AddressRepository.new.release_address(address_id)
      end

      def self.complete_change(old_address_id : Int64, new_address_id : Int64, vm_id : Int64) : Nil
        AddressRepository.new.complete_change(old_address_id, new_address_id, vm_id)
      end

      def self.free_count(host_id : Int64) : Int32
        AddressRepository.new.free_count(host_id)
      end

      def self.free_extra_count(host_id : Int64, same_vlan : VlanMatch, vm_mac : String?) : Int32
        AddressRepository.new.free_extra_count(host_id, same_vlan, vm_mac)
      end

      def self.release_reserved_on(conn : DB::Connection, host_id : Int64, vm_id : Int64) : Nil
        AddressRepository.new.release_reserved_on(conn, host_id, vm_id)
      end

      def self.lead_for(vm_id : Int64, family : Int32) : Address?
        AddressRepository.new.lead_for(vm_id, family)
      end

      def self.remove_address(host_id : Int64, host_name : String, address_id : Int64?, actor : Hotdish::Audit::Actor) : Nil
        id = address_id || raise Hotdish::VMs::ValidationError.new("that isn't a valid address id")
        owned = Hotdish.db.reader.query_one?("SELECT COUNT(*) FROM ips i JOIN subnets s ON s.id = i.subnet_id WHERE i.id = ? AND s.host_id = ?", id, host_id, as: Int64) || 0_i64
        raise Hotdish::VMs::NotFoundError.new("that address isn't on #{host_name}") if owned == 0
        Hotdish::VMs::IpPool.remove_address(id, actor)
      end
    end
  end
end

require "./ip_pool_v6"
