module Hotdish
  module Backups
    module Pipeline
      class CopyJob
        def begin_job(vm : String, backup_xml : String, domain_xml : String, disk : DomainXml::Disk, extra_targets : Array(String), checkpoint : String?, reporter : Jobs::Reporter) : Nil
          xml_path = File.join(Paths.scratch, "#{vm}-backup.xml")
          checkpoint_path = checkpoint.try { File.join(Paths.scratch, "#{vm}-checkpoint.xml") }
          File.write(xml_path, backup_xml, perm: 0o600)
          if checkpoint && checkpoint_path
            File.write(checkpoint_path, BackupXml.checkpoint(checkpoint, DomainXml.disks(domain_xml), disk, extra_targets), perm: 0o600)
          end
          reporter.phase("freeze")
          needs_thaw = false
          thawed = true
          begun = false
          begin
            needs_thaw = Virsh.freeze(vm, reporter)
            Virsh.backup_begin(vm, xml_path, checkpoint_path)
            begun = true
          ensure
            thawed = Virsh.thaw(vm, reporter) if needs_thaw
            File.delete?(xml_path)
            checkpoint_path.try { |path| File.delete?(path) }
            unless thawed
              message = "couldn't thaw #{vm} after three tries, its filesystems may still be frozen"
              reporter.log(message)
              Hooks.alert.call("backup_failed", "vm:#{vm}", message)
              Virsh.job_abort(vm) if begun
            end
          end
          raise Error.new("couldn't thaw #{vm} after three tries, its filesystems may still be frozen") unless thawed
        end

        def check_same_size!(size : Int64, earlier : Int64?) : Nil
          return if earlier.nil? || earlier == size
          raise Error.new("the disk is #{size} bytes but the backup it builds on was #{earlier}, this backup couldn't be restored so it wasn't kept")
        end
      end
    end
  end
end
