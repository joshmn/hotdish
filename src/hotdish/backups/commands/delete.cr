require "../pruner"
require "../s3_targets"
require "../store"

module Hotdish
  module Backups
    module Commands
      class Delete
        def initialize(@backup : Backup, @actor : Audit::Actor)
        end

        def call : Int64
          check_deletable!
          target = S3Targets.for_host(@backup.host_id)
          record_audit
          enqueue(target)
        end

        private def check_deletable! : Nil
          raise Error.new("only successful backups can be deleted") unless @backup.restorable?
          raise Error.new("a restore, a drill or another delete is using this backup, wait for it to finish") if Store.in_use?(@backup.id)
          count = Store.dependents(@backup.id).size
          return if count == 0
          raise Error.new("#{count} later #{count == 1 ? "backup builds" : "backups build"} on this one and can't be restored without it, so delete #{count == 1 ? "that one" : "those"} first")
        end

        private def record_audit : Nil
          details = {"backup_id" => @backup.id.to_s, "prefix" => @backup.object_prefix}
          Audit.record("backup.delete", @actor, target: "vm:#{@backup.vm_name}", details: details)
        end

        private def enqueue(target : HostTypes::S3Target) : Int64
          subject = Jobs::Subject.backup(@backup.id, @backup.vm_name, @backup.started_at)
          Jobs.enqueue("backup_delete", host_id: @backup.host_id, actor: @actor, vm_id: @backup.vm_id, params: {"backup_id" => @backup.id.to_s}, subject: subject) do |reporter|
            Pruner.delete(S3::Client.new(target), @backup, reporter)
          end
        end
      end
    end
  end
end
