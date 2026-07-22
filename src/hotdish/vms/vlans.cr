require "../host"
require "../hosts"
require "../jobs/runner"
require "./errors"
require "./ip_pool"

module Hotdish
  module VMs
    module Vlans
      Log = ::Log.for("vms.vlans")

      CLEANUP_KIND = "vlan.cleanup"

      NEEDED_SQL = <<-SQL
        SELECT vlan FROM subnets WHERE host_id = ? AND vlan IS NOT NULL
        UNION
        SELECT s.vlan FROM ips i
        JOIN subnets s ON s.id = i.subnet_id
        JOIN vms v ON v.id = i.vm_id
        WHERE v.host_id = ? AND i.state IN ('reserved', 'used') AND s.vlan IS NOT NULL
        SQL

      @@locks = {} of Int64 => Mutex
      @@mutex = Mutex.new

      def self.network_for(host : Host, network : HostTypes::NetworkSpec, vlan : Int32?, reporter : Jobs::Reporter) : HostTypes::NetworkSpec
        return network unless vlan
        reporter.phase("setting up vlan #{vlan} on #{host.name}")
        bridge = ensure_bridge(host, network.bridge, vlan)
        reporter.log("vlan #{vlan} goes through bridge #{bridge} on #{host.name}")
        network.copy_with(bridge: bridge)
      end

      def self.ensure_bridge(host : Host, bridge : String, vlan : Int32) : String
        lock(host.id).synchronize do
          name = host.ensure_vlan_bridge(bridge, vlan)
          remember(host.id, vlan)
          name
        end
      end

      def self.set_up(host_id : Int64) : Array(Int32)
        Hotdish.db.reader.query_all("SELECT vlan FROM host_vlans WHERE host_id = ? ORDER BY vlan", host_id, as: Int64).map(&.to_i32)
      end

      def self.needed(host_id : Int64) : Set(Int32)
        Hotdish.db.reader.query_all(NEEDED_SQL, host_id, host_id, as: Int64).map(&.to_i32).to_set
      end

      def self.unused(host_id : Int64) : Array(Int32)
        keep = needed(host_id)
        set_up(host_id).reject { |vlan| keep.includes?(vlan) }
      end

      def self.cleanup_unused(host_id : Int64, actor : Audit::Actor = Audit::Actor.system) : Int64?
        stale = unused(host_id)
        return nil if stale.empty?
        params = {"vlans" => stale.join(", ")}
        Jobs.enqueue(CLEANUP_KIND, host_id: host_id, actor: actor, params: params, subject: Jobs::Subject.host(host_id)) do |reporter|
          run_cleanup(host_id, reporter)
        end
      rescue error
        Log.warn(exception: error) { "couldn't queue the vlan cleanup for host #{host_id}: #{error.message}" }
        nil
      end

      def self.run_cleanup(host_id : Int64, reporter : Jobs::Reporter) : Nil
        host = Hosts.get(host_id)
        failed = [] of Int32
        lock(host_id).synchronize do
          stale = unused(host_id)
          reporter.log("nothing to remove on #{host.name}, every vlan is still in use") if stale.empty?
          stale.each do |vlan|
            reporter.phase("removing vlan #{vlan} from #{host.name}")
            begin
              host.remove_vlan_bridge(vlan)
              forget(host_id, vlan)
              reporter.log("vlan #{vlan} is gone from #{host.name}")
            rescue error
              Log.warn { "couldn't remove vlan #{vlan} from #{host.name}: #{error.message}" }
              reporter.log("couldn't remove vlan #{vlan} from #{host.name}: #{error.message}. Hot Dish will try again the next time a vlan pool or address is released on #{host.name}")
              failed << vlan
            end
          end
        end
        return if failed.empty?
        raise Error.new("couldn't remove vlan #{failed.join(", ")} from #{host.name}, see the log above")
      end

      def self.remember(host_id : Int64, vlan : Int32) : Nil
        Hotdish.db.writer.exec("INSERT OR IGNORE INTO host_vlans (host_id, vlan) VALUES (?, ?)", host_id, vlan)
      end

      def self.forget(host_id : Int64, vlan : Int32) : Nil
        Hotdish.db.writer.exec("DELETE FROM host_vlans WHERE host_id = ? AND vlan = ?", host_id, vlan)
      end

      private def self.lock(host_id : Int64) : Mutex
        @@mutex.synchronize { @@locks[host_id] ||= Mutex.new }
      end
    end
  end
end
