require "file_utils"
require "./restore_downloader"
require "./backups"
require "./naming"
require "./manifest"
require "./store"
require "./s3_targets"

module Hotdish
  module Backups
    module Recovery
      Log = ::Log.for("backups.recovery")

      SCRATCH_PATTERNS = [/\Aidentity-/, /-backup\.xml\z/, /-checkpoint\.xml\z/, /\.qcow2\z/, /-netplan\.yaml\z/, /-domain\.xml\z/, /\Ahotdish-drill\.xml\z/]

      def self.run : Nil
        step("aborting leftover libvirt backup jobs") { abort_libvirt_jobs }
        step("cleaning the scratch directory") { clean_scratch }
        clients = {} of Int64 => S3::Client
        step("looking up S3 targets") { S3Targets.all_hosts.each { |host_id, target| clients[host_id] = S3::Client.new(target) } }
        step("aborting unfinished uploads") { abort_uploads(clients) }
        step("settling interrupted backups") { settle_backups(clients) }
      end

      def self.abort_libvirt_jobs : Int32
        aborted = 0
        VMs::Repo.all.each do |vm|
          host = Hosts.get?(vm.host_id)
          next unless host && host.online?
          begin
            host.cancel_domain_job(vm.name)
            aborted += 1
          rescue ex
            Log.warn { "couldn't clear leftover libvirt backup jobs on #{vm.name}: #{ex.message}" }
          end
        end
        aborted
      end

      def self.clean_scratch : Int32
        removed = 0
        [Paths.scratch].each do |directory|
          next unless Dir.exists?(directory)
          Dir.each_child(directory) do |entry|
            if entry.matches?(/\Anbd-[0-9a-f]{12}\z/)
              FileUtils.rm_rf(File.join(directory, entry))
              removed += 1
              next
            end
            next unless SCRATCH_PATTERNS.any? { |pattern| entry.matches?(pattern) }
            removed += 1 if File.delete?(File.join(directory, entry))
          end
        end
        if Dir.exists?(Paths.disks)
          Dir.each_child(Paths.disks) do |entry|
            leftover = entry.ends_with?(RestoreDownloader::RESTORING_SUFFIX) || entry.ends_with?(RestoreDownloader::PIECE_SUFFIX)
            removed += 1 if leftover && File.delete?(File.join(Paths.disks, entry))
          end
        end
        removed
      end

      def self.resumed_prefixes : Array(String)
        Store.running_backups.select { |backup| Jobs::Resume.holding?(backup.job_id) }.map(&.object_prefix).select { |prefix| Naming.valid_prefix?(prefix) }
      end

      def self.abort_uploads(clients : Hash(Int64, S3::Client)) : Int32
        aborted = 0
        seen = Set(HostTypes::S3Target).new
        keep = resumed_prefixes
        clients.each_value do |client|
          next unless seen.add?(client.target)
          prefix = client.target.prefix.empty? ? "" : "#{client.target.prefix}/"
          begin
            if keep.empty?
              aborted += client.abort_incomplete(prefix)
            else
              client.incomplete_uploads(prefix).each do |(key, upload_id)|
                next if keep.any? { |kept| key.starts_with?(kept) }
                client.abort_upload(key, upload_id)
                aborted += 1
              end
            end
          rescue ex
            Log.warn { "couldn't abort unfinished uploads in #{client.target.bucket}: #{ex.message}" }
          end
        end
        aborted
      end

      def self.settle_backups(clients : Hash(Int64, S3::Client)) : Nil
        Store.running_backups.each do |backup|
          next if Jobs::Resume.holding?(backup.job_id)
          next if Jobs::Slots.waiting?(backup.job_id)
          client = clients[backup.host_id]?
          recovered = client && backup.kind != "database" && recover(client, backup)
          give_up(backup) unless recovered
        end
        Store.interrupted_drills
      end

      def self.settle_after_restart(job_id : Int64) : Nil
        backup = Store.backup_for_job(job_id) || return
        return unless backup.status == "running"
        client = S3Targets.for_host?(backup.host_id).try { |target| S3::Client.new(target) }
        if client && Naming.valid_prefix?(backup.object_prefix)
          begin
            client.abort_incomplete(backup.object_prefix)
          rescue ex
            Log.warn { "couldn't abort the unfinished upload for backup #{backup.id}: #{ex.message}" }
          end
        end
        recovered = client && backup.kind != "database" && recover(client, backup)
        give_up(backup) unless recovered
      end

      private def self.give_up(backup : Backup) : Nil
        Store.fail_backup(backup.id, "failed", "the panel restarted while this backup was running")
        error = Store.backup(backup.id).try(&.error) || "the panel restarted while this backup was running"
        if backup.kind == "database"
          Monitoring::Alerts.fire("backup_failed", "controller:db", "the database backup failed: #{error}")
        else
          Monitoring::Alerts.fire("backup_failed", "vm:#{backup.vm_name}", "the backup of #{backup.vm_name} failed: #{error}", backup.host_id)
        end
      end

      private def self.recover(client : S3::Client, backup : Backup) : Bool
        prefix = backup.object_prefix
        return false unless Naming.valid_prefix?(prefix)
        if client.head(prefix + Naming::MANIFEST_OBJECT)
          manifest = Manifest.parse(client.get(prefix + Naming::MANIFEST_OBJECT))
          if client.head(prefix + Naming::DISK_OBJECT) == manifest.size_bytes
            return false unless Store.recover_backup(backup.id, HostTypes::BackupResult.new(prefix, manifest.size_bytes, manifest.sha256, 0_i64, manifest.to_text))
            Monitoring::Alerts.resolve("backup_failed", "vm:#{backup.vm_name}")
            Log.info { "backup #{backup.id} had finished before the restart, marked it succeeded" }
            return true
          end
        end
        client.delete_prefix(prefix)
        false
      rescue ex
        Log.warn { "couldn't settle backup #{backup.id} after the restart: #{ex.message}" }
        false
      end

      private def self.step(name : String, &) : Nil
        yield
      rescue ex
        Log.error(exception: ex) { "startup recovery step failed: #{name}" }
      end
    end

    def self.recover_on_boot : Nil
      Recovery.run
    end
  end
end
