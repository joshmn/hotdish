module Hotdish
  module VMs
    class RescueRepository
      def find?(vm_id : Int64) : Rescue::Session?
        Hotdish.db.reader.query_one?(
          "SELECT vm_id, phase, was_running, error, started_by, started_at, updated_at FROM vm_rescues WHERE vm_id = ?", vm_id
        ) do |rs|
          Rescue::Session.new(rs.read(Int64), rs.read(String), rs.read(Int64) == 1, rs.read(String?), rs.read(String), rs.read(Int64), rs.read(Int64))
        end
      end

      def password(vm_id : Int64) : String?
        stored = Hotdish.db.reader.query_one?("SELECT password FROM vm_rescues WHERE vm_id = ?", vm_id, as: String)
        stored.try { |value| Hotdish.secret_box.decrypt(value) }
      end

      def interrupted(vm : VM, reporter : Jobs::Reporter) : Nil
        return unless find?(vm.id)
        Hotdish.db.writer.exec("UPDATE vm_rescues SET phase = 'stuck', error = ?, updated_at = unixepoch() WHERE vm_id = ?", Rescue::INTERRUPTED, vm.id)
        Repo.publish_state(vm.id)
        reporter.log("#{vm.name} stays in rescue mode. Use Leave rescue to put it back, or Boot the rescue system again")
      end

      def in_rescue!(vm : VM) : Rescue::Session
        raise Error.new("#{vm.name} isn't in rescue mode") unless vm.status == "rescue"
        find?(vm.id) || raise Error.new("#{vm.name} is marked as in rescue mode, but Hot Dish has no record of it. Use Leave rescue to put it back")
      end

      def backup_running?(vm_id : Int64) : Bool
        Hotdish.db.reader.query_one("SELECT COUNT(*) FROM backups WHERE vm_id = ? AND status = 'running'", vm_id, as: Int64) > 0
      end

      def set_phase(vm_id : Int64, phase : String, error : String? = nil) : Nil
        Hotdish.db.writer.exec("UPDATE vm_rescues SET phase = ?, error = ?, updated_at = unixepoch() WHERE vm_id = ?", phase, error, vm_id)
        Repo.publish_state(vm_id)
      end

      def forget(vm_id : Int64) : Nil
        Hotdish.db.transaction do |conn|
          conn.exec("DELETE FROM vm_rescues WHERE vm_id = ?", vm_id)
          conn.exec("UPDATE vms SET updated_at = unixepoch() WHERE id = ?", vm_id)
        end
        Repo.publish_state(vm_id)
      end
    end
  end
end
