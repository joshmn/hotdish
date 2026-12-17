module Hotdish
  module Hosts
    class HostUpdates
      def restarting(machines : Array(VMs::VM)) : Array(String)
        machines.select { |machine| machine.desired_state == "running" && machine.status == "ready" }.map(&.name).sort!
      end

      def upgrading?(id : Int64) : Bool
        Hotdish.db.reader.query_one("SELECT COUNT(*) FROM jobs WHERE host_id = ? AND kind = 'host.upgrade' AND status IN ('queued', 'running')", id, as: Int64) > 0
      end
    end
  end
end
