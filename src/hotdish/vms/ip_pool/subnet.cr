module Hotdish
  module VMs
    module IpPool
      record Subnet,
        id : Int64,
        host_id : Int64,
        cidr : String,
        gateway : String,
        dns : Array(String),
        excluded : Array(String),
        created_at : Int64,
        kind : String = "block",
        prefix : Int32 = 24,
        on_link : Bool = false,
        vlan : Int32? = nil,
        family : Int32 = 4,
        routed : Bool = false do
        include JSON::Serializable

        COLUMNS = "id, host_id, cidr, gateway, dns, excluded, created_at, kind, COALESCE(prefix, 32), on_link, vlan, family, routed"

        def self.from_rs(rs : DB::ResultSet) : Subnet
          new(rs.read(Int64), rs.read(Int64), rs.read(String), rs.read(String),
            Array(String).from_json(rs.read(String)), Array(String).from_json(rs.read(String)), rs.read(Int64),
            rs.read(String), rs.read(Int64).to_i32, rs.read(Int64) == 1, rs.read(Int64?).try(&.to_i32),
            rs.read(Int64).to_i32, rs.read(Int64) == 1)
        end

        def list? : Bool
          kind == "list"
        end

        def ipv6? : Bool
          family == 6
        end
      end
    end
  end
end
