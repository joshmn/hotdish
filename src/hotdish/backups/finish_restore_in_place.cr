module Hotdish
  module Backups
    class FinishRestoreInPlace
      def initialize(@vm_id : Int64, @vm_name : String, @backup_id : Int64, @actor : Audit::Actor, @reporter : Jobs::Reporter)
      end

      def call(& : -> {Backup?, Host | Int64}) : Nil
        target = settle { yield }
        host = target.is_a?(Host) ? target : Hosts.get?(target)
        return unless host
        VMs::Limits.reapply(host, @vm_id, @reporter)
        VMs::Service.reapply_autostart(host, @vm_id, @reporter)
      end

      private def settle(& : -> {Backup?, Host | Int64}) : Host | Int64
        backup, target = yield
        Service.record_restored(@vm_id, backup) if backup
        Hotdish.db.writer.exec("UPDATE vms SET desired_state = 'running', updated_at = unixepoch() WHERE id = ?", @vm_id)
        Audit.record("backup.restored", @actor, target: "vm:#{@vm_name}", details: {"backup_id" => @backup_id.to_s, "mode" => "in_place"})
        target
      rescue ex : Jobs::Cancelled
        raise ex
      rescue ex
        Audit.record("backup.restored", @actor, target: "vm:#{@vm_name}", details: {"backup_id" => @backup_id.to_s, "mode" => "in_place", "error" => ex.message.to_s}, result: Audit::Result::Failed)
        raise ex
      end
    end
  end
end
