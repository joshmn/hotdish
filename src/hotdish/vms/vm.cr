require "json"
require "./errors"
require "./ip_pool"
require "./moving"

module Hotdish
  module VMs
    record VM,
      id : Int64,
      host_id : Int64,
      name : String,
      uuid : String?,
      mac : String,
      image_id : Int64,
      script_id : Int64?,
      baseline : Bool,
      protected : Bool,
      vcpus : Int32,
      ram_mb : Int64,
      disk_gb : Int64,
      desired_state : String,
      status : String,
      tailscale_ip : String?,
      tailscale_device_id : String?,
      notes : String,
      created_at : Int64,
      updated_at : Int64,
      ip_address : String?,
      username : String,
      ipv6_address : String? = nil do
      include JSON::Serializable

      def self.from_rs(rs : DB::ResultSet) : VM
        new(
          rs.read(Int64), rs.read(Int64), rs.read(String), rs.read(String?), rs.read(String),
          rs.read(Int64), rs.read(Int64?), rs.read(Int64) == 1, rs.read(Int64) == 1,
          rs.read(Int32), rs.read(Int64), rs.read(Int64), rs.read(String), rs.read(String),
          rs.read(String?), rs.read(String?), rs.read(String), rs.read(Int64), rs.read(Int64), rs.read(String?), rs.read(String),
          rs.read(String?)
        )
      end

      def protected? : Bool
        @protected
      end

      def baseline? : Bool
        @baseline
      end

      def ready? : Bool
        status == "ready"
      end

      def provisioning? : Bool
        status == "provisioning"
      end

      def failed? : Bool
        status == "failed"
      end

      def deleting? : Bool
        status == "deleting"
      end

      def rescue? : Bool
        status == "rescue"
      end

      def desired_running? : Bool
        desired_state == "running"
      end
    end

    module Repo
      SELECT = <<-SQL
        SELECT v.id, v.host_id, v.name, v.uuid, v.mac, v.image_id, v.script_id, v.baseline, v.protected,
          v.vcpus, v.ram_mb, v.disk_gb, v.desired_state,
          CASE WHEN EXISTS (SELECT 1 FROM vm_rescues r WHERE r.vm_id = v.id) THEN 'rescue' ELSE v.status END,
          v.tailscale_ip, v.tailscale_device_id,
          v.notes, v.created_at, v.updated_at,
          (SELECT i.address FROM ips i JOIN subnets s ON s.id = i.subnet_id WHERE i.vm_id = v.id AND s.family = 4 AND i.state IN ('used', 'reserved')
           ORDER BY i.is_primary DESC, i.state = 'reserved', i.id LIMIT 1),
          v.username,
          (SELECT i.address FROM ips i JOIN subnets s ON s.id = i.subnet_id WHERE i.vm_id = v.id AND s.family = 6 AND i.state IN ('used', 'reserved')
           ORDER BY i.state = 'reserved', i.id LIMIT 1)
        FROM vms v
        SQL

      def self.all : Array(VM)
        Hotdish.db.reader.query_all("#{SELECT} ORDER BY v.name") { |rs| VM.from_rs(rs) }
      end

      def self.for_host(host_id : Int64) : Array(VM)
        Hotdish.db.reader.query_all("#{SELECT} WHERE v.host_id = ? ORDER BY v.name", host_id) { |rs| VM.from_rs(rs) }
      end

      def self.addresses(vm_id : Int64) : Array(IpPool::Address)
        IpPool.addresses_for(vm_id)
      end

      def self.find?(id : Int64) : VM?
        Hotdish.db.reader.query_one?("#{SELECT} WHERE v.id = ?", id) { |rs| VM.from_rs(rs) }
      end

      def self.find!(id : Int64) : VM
        find?(id) || raise NotFoundError.new("that VM doesn't exist anymore")
      end

      def self.find_by_name?(name : String) : VM?
        Hotdish.db.reader.query_one?("#{SELECT} WHERE v.name = ?", name) { |rs| VM.from_rs(rs) }
      end

      def self.find_by_name!(name : String) : VM
        find_by_name?(name) || raise NotFoundError.new("there's no VM named #{name}")
      end

      def self.set_status(id : Int64, status : String) : Nil
        Hotdish.db.writer.exec("UPDATE vms SET state_changed_at = CASE WHEN status = ? THEN state_changed_at ELSE unixepoch() END, status = ?, updated_at = unixepoch() WHERE id = ?", status, status, id)
        publish_state(id)
      end

      def self.state_changed(host_id : Int64, name : String, at : Int64) : Nil
        Hotdish.db.writer.exec("UPDATE vms SET state_changed_at = ? WHERE host_id = ? AND name = ?", at, host_id, name)
      end

      def self.state_changed_at(id : Int64) : Int64?
        Hotdish.db.reader.query_one?("SELECT state_changed_at FROM vms WHERE id = ?", id, as: Int64?)
      end

      def self.state_changed_all : Hash(Int64, Int64)
        found = {} of Int64 => Int64
        Hotdish.db.reader.query_each("SELECT id, state_changed_at FROM vms WHERE state_changed_at IS NOT NULL") do |rs|
          found[rs.read(Int64)] = rs.read(Int64)
        end
        found
      end

      def self.set_desired_state(id : Int64, desired_state : String) : Nil
        Hotdish.db.writer.exec("UPDATE vms SET desired_state = ?, updated_at = unixepoch() WHERE id = ?", desired_state, id)
        publish_state(id)
      end

      def self.publish_state(id : Int64) : Nil
        vm = find?(id)
        return unless vm
        status = vm.ready? && Moving.active?(vm.id) ? "moving" : vm.status
        Events.publish("vm:#{vm.name}", "state", {status: status, desired_state: vm.desired_state})
      end
    end
  end
end
