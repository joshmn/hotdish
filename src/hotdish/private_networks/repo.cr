require "json"
require "./errors"

module Hotdish
  module PrivateNetworks
    record Network, id : Int64, host_id : Int64, name : String, cidr : String, created_at : Int64 do
      include JSON::Serializable

      def self.from_rs(rs : DB::ResultSet) : Network
        new(rs.read(Int64), rs.read(Int64), rs.read(String), rs.read(String), rs.read(Int64))
      end

      def key : String
        "hd-priv-#{id}"
      end

      def interface : String
        "hdpriv#{id}"
      end

      def bridge : String
        "hdp#{id}"
      end

      def netplan_path : String
        "/etc/netplan/60-hotdish-private-#{id}.yaml"
      end

      def base : String
        cidr.split("/").first.rpartition('.').first
      end

      def prefix : Int32
        cidr.split("/").last.to_i
      end
    end

    record Member, network_id : Int64, vm_id : Int64, address : String, mac : String, created_at : Int64 do
      include JSON::Serializable

      def self.from_rs(rs : DB::ResultSet) : Member
        new(rs.read(Int64), rs.read(Int64), rs.read(String), rs.read(String), rs.read(Int64))
      end
    end

    module Repo
      NETWORK_COLUMNS = "id, host_id, name, cidr, created_at"
      MEMBER_COLUMNS  = "network_id, vm_id, address, mac, created_at"

      def self.all : Array(Network)
        Hotdish.db.reader.query_all("SELECT #{NETWORK_COLUMNS} FROM private_networks ORDER BY host_id, name") { |rs| Network.from_rs(rs) }
      end

      def self.for_host(host_id : Int64) : Array(Network)
        Hotdish.db.reader.query_all("SELECT #{NETWORK_COLUMNS} FROM private_networks WHERE host_id = ? ORDER BY name", host_id) { |rs| Network.from_rs(rs) }
      end

      def self.find?(id : Int64) : Network?
        Hotdish.db.reader.query_one?("SELECT #{NETWORK_COLUMNS} FROM private_networks WHERE id = ?", id) { |rs| Network.from_rs(rs) }
      end

      def self.find!(id : Int64) : Network
        find?(id) || raise NotFoundError.new("that private network doesn't exist")
      end

      def self.find_by_name?(host_id : Int64, name : String) : Network?
        Hotdish.db.reader.query_one?("SELECT #{NETWORK_COLUMNS} FROM private_networks WHERE host_id = ? AND name = ?", host_id, name) { |rs| Network.from_rs(rs) }
      end

      def self.insert(host_id : Int64, name : String) : Network
        Hotdish.db.transaction do |conn|
          id = conn.exec("INSERT INTO private_networks (host_id, name, cidr) VALUES (?, ?, '')", host_id, name).last_insert_id
          taken = conn.query_all("SELECT cidr FROM private_networks WHERE host_id = ? AND id != ?", host_id, id, as: String).to_set
          third = (id % 256).to_i
          256.times do |offset|
            candidate = "10.200.#{(third + offset) % 256}.0/24"
            next if taken.includes?(candidate)
            conn.exec("UPDATE private_networks SET cidr = ? WHERE id = ?", candidate, id)
            break
          end
        end
        find_by_name?(host_id, name).not_nil!
      end

      def self.delete(id : Int64) : Nil
        Hotdish.db.writer.exec("DELETE FROM private_networks WHERE id = ?", id)
      end

      def self.members(network_id : Int64) : Array(Member)
        Hotdish.db.reader.query_all("SELECT #{MEMBER_COLUMNS} FROM private_network_members WHERE network_id = ? ORDER BY vm_id", network_id) { |rs| Member.from_rs(rs) }
      end

      def self.member?(network_id : Int64, vm_id : Int64) : Member?
        Hotdish.db.reader.query_one?("SELECT #{MEMBER_COLUMNS} FROM private_network_members WHERE network_id = ? AND vm_id = ?", network_id, vm_id) { |rs| Member.from_rs(rs) }
      end

      def self.memberships(vm_id : Int64) : Array(Member)
        Hotdish.db.reader.query_all("SELECT #{MEMBER_COLUMNS} FROM private_network_members WHERE vm_id = ? ORDER BY network_id", vm_id) { |rs| Member.from_rs(rs) }
      end

      def self.add_member(network_id : Int64, vm_id : Int64, address : String, mac : String) : Nil
        Hotdish.db.writer.exec("INSERT INTO private_network_members (network_id, vm_id, address, mac) VALUES (?, ?, ?, ?)", network_id, vm_id, address, mac)
      end

      def self.remove_member(network_id : Int64, vm_id : Int64) : Nil
        Hotdish.db.writer.exec("DELETE FROM private_network_members WHERE network_id = ? AND vm_id = ?", network_id, vm_id)
      end

      def self.used_addresses(network_id : Int64) : Set(String)
        Hotdish.db.reader.query_all("SELECT address FROM private_network_members WHERE network_id = ?", network_id, as: String).to_set
      end

      def self.mac_taken?(mac : String) : Bool
        members = Hotdish.db.reader.query_one("SELECT COUNT(*) FROM private_network_members WHERE mac = ?", mac, as: Int64)
        vms = Hotdish.db.reader.query_one("SELECT COUNT(*) FROM vms WHERE lower(mac) = ?", mac, as: Int64)
        members > 0 || vms > 0
      end
    end
  end
end
