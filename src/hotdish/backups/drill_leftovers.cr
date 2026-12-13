require "../database"
require "../hosts"
require "../jobs/reporter"
require "../vms/vm"

module Hotdish
  module Backups
    module DrillLeftovers
      Log = ::Log.for("backups.drill_leftovers")

      FINISHED = "j.status IN ('succeeded', 'failed', 'cancelled')"
      ACTIVE   = "j.status NOT IN ('succeeded', 'failed', 'cancelled')"

      def self.active?(host_id : Int64, name : String) : Bool
        names(host_id, ACTIVE).includes?(name)
      end

      def self.sweep(host_id : Int64) : Nil
        host = Hosts.get?(host_id)
        return unless host && host.online?
        finished = names(host_id, FINISHED) - names(host_id, ACTIVE)
        return if finished.empty?
        managed = VMs::Repo.for_host(host_id).map(&.name).to_set
        host.list_domains.each do |domain|
          next if managed.includes?(domain.name) || !finished.includes?(domain.name)
          host.remove_domain(domain.name)
          Log.info { "removed #{domain.name} from #{host.name}, an interrupted drill left it behind" }
        end
      rescue error : Host::Error
        Log.warn { "couldn't check host #{host_id} for drill vms left behind: #{error.message}" }
      end

      def self.remove(host : Host, name : String, reporter : Jobs::Reporter) : Nil
        return unless host.online? && host.list_domains.any? { |domain| domain.name == name }
        host.remove_domain(name)
        reporter.log("removed the drill VM #{name}")
      rescue error : Host::Error
        reporter.log("couldn't remove the drill VM #{name} yet, Hot Dish tries again when #{host.name} reconnects: #{error.message}")
      end

      private def self.names(host_id : Int64, condition : String) : Set(String)
        Hotdish.db.reader.query_all(<<-SQL, host_id, as: String).to_set
          SELECT json_extract(j.params, '$.drill_vm') FROM jobs j
          WHERE j.kind = 'drill' AND j.host_id = ? AND #{condition}
            AND json_valid(j.params) AND json_extract(j.params, '$.drill_vm') IS NOT NULL
          SQL
      end
    end
  end
end
