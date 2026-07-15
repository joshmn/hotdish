require "./backups"
require "./store"
require "./service"
require "./recovery"

module Hotdish
  module Backups
    module Resumers
      def self.install : Nil
        backup = ->(job : Jobs::Job, reporter : Jobs::DatabaseReporter, outcome : Jobs::Resume::Outcome) { resume_backup(job, reporter, outcome) }
        restore = ->(job : Jobs::Job, reporter : Jobs::DatabaseReporter, outcome : Jobs::Resume::Outcome) { resume_restore(job, reporter, outcome) }
        Jobs::Resume.register("backup", Jobs::Resume::Handler.new(["backup"], backup, lost: ->(job : Jobs::Job) { Recovery.settle_after_restart(job.id) }))
        Jobs::Resume.register("restore", Jobs::Resume::Handler.new(["restore", "restore_urls", "restore_chain"], restore, lost: ->(job : Jobs::Job) { restore_lost(job) }))
      end

      def self.resume_backup(job : Jobs::Job, reporter : Jobs::Reporter, outcome : Jobs::Resume::Outcome) : Nil
        backup = Store.backup_for_job(job.id) || raise Error.new("there's no backup recorded for this job")
        vm_id = backup.vm_id || job.vm_id || raise Error.new("the VM for this backup no longer exists")
        actor = Audit::Actor.new(job.actor)
        Service.settle_backup(backup.id, backup.vm_name, backup.host_id, actor) do
          HostTypes::BackupResult.from_json(outcome.value!.to_json)
        end
        Service.after_backup(backup.id, vm_id, backup.vm_name, actor, reporter)
      end

      def self.resume_restore(job : Jobs::Job, reporter : Jobs::Reporter, outcome : Jobs::Resume::Outcome) : Nil
        params = params_for(job)
        backup_id = params["backup_id"]?.try(&.to_i64?) || 0_i64
        vm_id = job.vm_id || raise Error.new("the VM for this restore no longer exists")
        name = job.vm_name || raise Error.new("the VM for this restore no longer exists")
        actor = Audit::Actor.new(job.actor)
        if params["mode"]? == "new"
          host = Hosts.get?(job.host_id) || raise Error.new("the host for #{name} isn't connected")
          address_id = Hotdish.db.reader.query_one?("SELECT id FROM ips WHERE vm_id = ? AND state IN ('reserved', 'used') ORDER BY is_primary DESC, id LIMIT 1", vm_id, as: Int64)
          Service.settle_restore_new(vm_id, name, address_id, host, backup_id, actor, reporter) { outcome.value! }
        else
          Service.settle_restore_in_place(vm_id, name, backup_id, actor) { outcome.value! }
        end
      end

      private def self.restore_lost(job : Jobs::Job) : Nil
        return unless params_for(job)["mode"]? == "new"
        vm_id = job.vm_id || return
        Hotdish.db.writer.exec("UPDATE vms SET status = 'failed', updated_at = unixepoch() WHERE id = ? AND status = 'provisioning'", vm_id)
      end

      private def self.params_for(job : Jobs::Job) : Hash(String, String)
        parsed = JSON.parse(job.params).as_h? || return {} of String => String
        parsed.compact_map { |key, value| value.as_s?.try { |text| {key, text} } }.to_h
      rescue JSON::ParseException
        {} of String => String
      end
    end
  end
end
