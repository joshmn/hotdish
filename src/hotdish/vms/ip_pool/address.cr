module Hotdish
  module VMs
    module IpPool
      record Address,
        id : Int64,
        subnet_id : Int64,
        address : String,
        state : String,
        vm_id : Int64?,
        prefix : Int32,
        gateway : String,
        dns : Array(String),
        on_link : Bool = false,
        provider_mac : String? = nil,
        is_primary : Bool = false,
        vlan : Int32? = nil,
        family : Int32 = 4,
        routed : Bool = false do
        include JSON::Serializable

        def self.from_rs(rs : DB::ResultSet) : Address
          id = rs.read(Int64)
          subnet_id = rs.read(Int64)
          address = rs.read(String)
          state = rs.read(String)
          vm_id = rs.read(Int64?)
          prefix = rs.read(Int64).to_i32
          gateway = rs.read(String)
          dns = Array(String).from_json(rs.read(String))
          on_link = rs.read(Int64) == 1
          provider_mac = rs.read(String?)
          primary = rs.read(Int64) == 1
          vlan = rs.read(Int64?).try(&.to_i32)
          family = rs.read(Int64).to_i32
          routed = rs.read(Int64) == 1
          prefix = 128 if family == 6 && routed
          new(id, subnet_id, address, state, vm_id, prefix, gateway, dns, on_link, provider_mac, primary, vlan, family, routed)
        end

        def free? : Bool
          state == "free"
        end

        def ipv6? : Bool
          family == 6
        end

        def to_spec : HostTypes::AddressSpec
          HostTypes::AddressSpec.new(address, prefix, gateway, dns, on_link, routed)
        end
      end
    end
  end
end
