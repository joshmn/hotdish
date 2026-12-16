module Hotdish
  module VMs
    class FinishCreate
      def initialize(@vm_id : Int64, @name : String, @address_id : Int64?, @address : String, @actor : Audit::Actor, @reporter : Jobs::Reporter)
      end

      def call(& : -> String) : Nil
        uuid = yield
        Hotdish.db.writer.exec("UPDATE vms SET uuid = ?, updated_at = unixepoch() WHERE id = ?", uuid, @vm_id)
        @address_id.try { |id| IpPool.mark_used(id) }
        IpPool.mark_reserved_used(@vm_id)
        @reporter.phase("reading the VM's network info")
        Repo.find?(@vm_id).try { |created| Service.refresh_guest_info(created) }
        Repo.set_status(@vm_id, "ready")
        Firewalls::Service.after_create(@vm_id, @reporter)
        Audit.record("vm.created", @actor, @name, {"uuid" => uuid, "address" => @address})
      rescue error
        Repo.set_status(@vm_id, "failed")
        Audit.record("vm.created", @actor, @name, {"error" => error.message.to_s}, Audit::Result::Failed)
        raise error
      end
    end
  end
end
