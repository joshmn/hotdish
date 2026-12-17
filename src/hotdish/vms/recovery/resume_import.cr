module Hotdish
  module VMs
    module Recovery
      class ResumeImport
        def resume_import(job : Jobs::Job, reporter : Jobs::Reporter, outcome : Jobs::Resume::Outcome) : Nil
          host = Hosts.get(job.host_id)
          fallback = outcome.value.try(&.as_s?)
          restart_at = job.text_params["restart_at"]?.try(&.to_i64?).try { |seconds| Time.unix(seconds) }
          if fallback && (vm = unfinished_imports(job).find { |entry| entry.uuid.try { |uuid| fallback.includes?(uuid) } })
            ImportJob.new.take_over(vm.id, fallback)
            ImportJob.new.settle_in(host, Repo.find!(vm.id), job.audit_actor, restart_at, reporter)
          end
          left = settle_import(job, reporter)
          outcome.error.try { |error| raise error }
          raise Error.new("the panel restarted before it got to #{left.join(", ")}, so bring #{left.size == 1 ? "it" : "them"} in again") unless left.empty?
        end

        def settle_import(job : Jobs::Job, reporter : Jobs::Reporter) : Array(String)
          names = unfinished_imports(job).map do |vm|
            CreateReservation.new.abort_create(vm.id)
            Audit.record("vm.imported", job.audit_actor, vm.name, {"error" => "the panel restarted", "job_id" => job.id.to_s}, Audit::Result::Failed)
            vm.name
          end
          pools = (job.text_params["pools"]? || "").split(',').compact_map(&.to_i64?)
          drop_import_pools(pools, job.audit_actor, reporter)
          unless names.empty?
            reporter.log("#{names.join(", ")} didn't make it into Hot Dish, so bring #{names.size == 1 ? "it" : "them"} in again. If the host says a disk file already exists, check which files the VM uses before you delete anything")
          end
          names
        end

        def clear_stranded_imports(before : Int64) : Nil
          ids = Hotdish.db.reader.query_all(<<-SQL, before, as: Int64)
            SELECT id FROM vms
            WHERE origin = 'imported' AND status = 'provisioning' AND created_at < ?
              AND NOT EXISTS (SELECT 1 FROM jobs WHERE jobs.kind = 'vm.import' AND jobs.host_id = vms.host_id AND jobs.status IN ('queued', 'running'))
            SQL
          ids.each { |id| CreateReservation.new.abort_create(id) }
          Log.info { "cleared #{ids.size} unfinished #{ids.size == 1 ? "import" : "imports"}, look at the host again to bring them in" } unless ids.empty?
        end

        def drop_import_pools(ids : Array(Int64), actor : Audit::Actor, reporter : Jobs::Reporter) : Nil
          dropped = Import.drop_unused_pools(ids, actor)
          reporter.log("removed the address #{dropped.size == 1 ? "pool" : "pools"} #{dropped.join(", ")} that no VM ended up using") unless dropped.empty?
        end

        private def unfinished_imports(job : Jobs::Job) : Array(VM)
          names = import_names(job)
          Repo.all.select { |vm| vm.host_id == job.host_id && vm.provisioning? && names.includes?(vm.name) }
        end

        def import_names(job : Jobs::Job) : Array(String)
          (job.text_params["vms"]? || "").split(", ").reject(&.empty?)
        end
      end
    end
  end
end
