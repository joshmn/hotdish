module Hotdish
  module Monitoring
    class VMSubjects
      NOT_MOVING = "id NOT IN (SELECT vm_id FROM vm_moves WHERE state IN ('running', 'switched'))"
      NOT_RESCUE = "id NOT IN (SELECT vm_id FROM vm_rescues)"

      getter scope : Set(Int64)

      def initialize(now : Int64)
        @scope = ObservedHosts.new(now).scope
      end

      def for_disks : Array({Int64, String})
        rows("status = 'ready' AND #{NOT_MOVING}")
      end

      def expected_running : Array({Int64, String})
        rows("desired_state = 'running' AND status = 'ready' AND #{NOT_MOVING} AND #{NOT_RESCUE}")
      end

      def for_agents : Array({Int64, String})
        rows("status = 'ready' AND #{NOT_MOVING} AND #{NOT_RESCUE} AND id NOT IN (SELECT vm_id FROM vm_iso_installs WHERE agent_seen_at IS NULL)")
      end

      private def rows(where : String) : Array({Int64, String})
        rows = Hotdish.db.reader.query_all("SELECT host_id, name FROM vms WHERE #{where}") { |rs| {rs.read(Int64), rs.read(String)} }
        rows.select! { |(host_id, _)| @scope.includes?(host_id) }
      end
    end
  end
end
