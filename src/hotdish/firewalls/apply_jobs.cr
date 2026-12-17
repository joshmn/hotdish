module Hotdish
  module Firewalls
    class ApplyJobs
      def reapply(vms : Array(VMs::VM), actor : Audit::Actor, reason : String, subject : Jobs::Subject? = nil) : Array(Int64)
        vms.group_by(&.host_id).map do |host_id, group|
          enqueue(host_id, group.map(&.id), actor, "firewall.apply", nil, reason, subject: subject)
        end
      end

      def enqueue(host_id : Int64, vm_ids : Array(Int64), actor : Audit::Actor, kind : String, vm_id : Int64?, reason : String? = nil, force : Bool = false, subject : Jobs::Subject? = nil) : Int64
        params = {"vm_ids" => vm_ids.join(",")}
        params["firewall"] = reason if reason
        Jobs.enqueue(kind, host_id: host_id, actor: actor, vm_id: vm_id, params: params, subject: subject) do |reporter|
          failed = [] of String
          vm_ids.each do |id|
            reporter.check_cancelled!
            vm = VMs::Repo.find?(id)
            next reporter.log("vm #{id} no longer exists, skipping it") unless vm
            reporter.phase("updating the firewall on #{vm.name}")
            failed << vm.name unless ApplyRules.new(vm, reporter, force).call
          end
          raise Error.new("couldn't update the firewall on #{failed.join(", ")}") unless failed.empty?
        end
      end

      def resume(job : Jobs::Job) : Nil
        ids = job.vm_id.try { |id| [id] } || job_vm_ids(job)
        return if ids.empty?
        vms = ids.compact_map { |id| VMs::Repo.find?(id) }
        return if vms.empty?
        reapply(vms, job.audit_actor, "after a restart", job.subject_type == Jobs::Subject::FIREWALL ? job.subject : nil)
      end

      private def job_vm_ids(job : Jobs::Job) : Array(Int64)
        raw = JSON.parse(job.params).as_h?.try(&.["vm_ids"]?).try(&.as_s?) || ""
        raw.split(',').compact_map(&.strip.to_i64?)
      rescue JSON::ParseException
        [] of Int64
      end

      def after_create(vm_id : Int64, reporter : Jobs::Reporter) : Nil
        vm = VMs::Repo.find?(vm_id)
        return unless vm
        return if Repo.desired(vm.id).nil?
        reporter.phase("checking the firewall")
        ApplyRules.new(vm, reporter, force: true).call
      rescue error
        reporter.log("couldn't check the firewall: #{error.message}")
      end
    end
  end
end
