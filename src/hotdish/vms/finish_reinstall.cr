module Hotdish
  module VMs
    class FinishReinstall
      def initialize(@host : Host, @vm : VM, @image_name : String, @address : String, @actor : Audit::Actor, @reporter : Jobs::Reporter)
      end

      def call(uuid : String) : Nil
        Hotdish.db.writer.exec("UPDATE vms SET uuid = ?, updated_at = unixepoch() WHERE id = ?", uuid, @vm.id)
        Hotdish.db.writer.exec("UPDATE vm_disks SET pending_start = 0, updated_at = unixepoch() WHERE vm_id = ?", @vm.id)
        Service.reapply_autostart(@host, @vm.id, @reporter)
        warnings = Service.restore_extra_networking(@host, Repo.find?(@vm.id) || @vm, @reporter)
        @reporter.phase("reading the VM's network info")
        Repo.find?(@vm.id).try { |fresh| Service.refresh_guest_info(fresh) }
        Repo.set_status(@vm.id, "ready")
        @reporter.log("reinstalled #{@vm.name} from #{@image_name}")
        done = {"uuid" => uuid, "image" => @image_name, "address" => @address}
        done["warnings"] = warnings.join("; ") unless warnings.empty?
        Audit.record("vm.reinstalled", @actor, @vm.name, done)
      end
    end
  end
end
