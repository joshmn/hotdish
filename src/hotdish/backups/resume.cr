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
        install_waiting
      end

      def self.install_waiting : Nil
        Jobs::Slots.register("backup") do |job|
          backup_id = number(job, "backup_id") || raise Error.new("job #{job.id} has no backup id")
          vm_id = job.vm_id
          actor = job.audit_actor
          ->(reporter : Jobs::DatabaseReporter) { Service.run_backup(backup_id, vm_id, actor, reporter) }
        end
        Jobs::Slots.register("drill") do |job|
          drill_id = number(job, "drill_id") || raise Error.new("job #{job.id} has no drill id")
          name = params_for(job)["drill_vm"]? || raise Error.new("job #{job.id} has no drill name")
          vm_id = job.vm_id
          actor = job.audit_actor
          ->(reporter : Jobs::DatabaseReporter) { Service.run_drill_job(drill_id, vm_id, name, actor, reporter) }
        end
        Jobs::Slots.register("restore") do |job|
          params = params_for(job)
          backup_id = number(job, "backup_id") || raise Error.new("job #{job.id} has no backup id")
          name = job.vm_name || raise Error.new("job #{job.id} has no VM name")
          vm_id = job.vm_id
          actor = job.audit_actor
          if params["mode"]? == "new"
            address = number(job, "address_id").try { |id| VMs::IpPool.find_by_id?(id) }
            ipv6 = number(job, "ipv6_id").try { |id| VMs::IpPool.find_by_id?(id) }
            ->(reporter : Jobs::DatabaseReporter) { Service.run_restore_new(vm_id, name, backup_id, address, ipv6, actor, reporter) }
          else
            ->(reporter : Jobs::DatabaseReporter) { Service.run_restore_in_place(backup_id, vm_id, name, actor, reporter) }
          end
        end
      end

      private def self.number(job : Jobs::Job, key : String) : Int64?
        params_for(job)[key]?.try(&.to_i64?)
      end

      def self.resume_backup(job : Jobs::Job, reporter : Jobs::Reporter, outcome : Jobs::Resume::Outcome) : Nil
        backup = Store.backup_for_job(job.id) || raise Error.new("there's no backup recorded for this job")
        vm_id = backup.vm_id || job.vm_id || raise Error.new("the VM for this backup no longer exists")
        actor = job.audit_actor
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
        actor = job.audit_actor
        if params["mode"]? == "new"
          host = Hosts.get?(job.host_id) || raise Error.new("the host for #{name} isn't connected")
          address_id = Hotdish.db.reader.query_one?("SELECT id FROM ips WHERE vm_id = ? AND state IN ('reserved', 'used') ORDER BY is_primary DESC, id LIMIT 1", vm_id, as: Int64)
          Service.settle_restore_new(vm_id, name, address_id, host, backup_id, actor, reporter) do
            outcome.value!
            network = VMs::Repo.find?(vm_id).try { |vm| VMs::Networking.network_spec_for(vm.id, vm.mac, VMs::Service.bridge_for(host)) }
            network.try { |spec| Service.finish_network(host, vm_id, spec, reporter) }
          end
        else
          Service.settle_restore_in_place(vm_id, name, backup_id, actor) do
            outcome.value!
            Store.backup(backup_id).try { |backup| Service.record_restored(vm_id, backup) }
          end
          Hosts.get?(job.host_id).try { |host| Service.reapply_settings(host, vm_id, reporter) }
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
