require "./drill_size"
require "./commands/back_up"
require "./commands/run_backup"
require "./finish_backup"
require "./commands/restore"
require "./commands/start_drill"
require "./commands/run_drill"
require "./commands/restore_in_place"
require "./commands/run_restore_in_place"
require "./commands/restore_as_new"
require "./commands/run_restore_as_new"
require "./queries/last_and_next"
require "./restore_requests"
require "./presigned_restore"
require "./manifest_facts"
require "./restore_inventory"
require "./guest_profile"
require "./backup_requirements"
require "./finish_restore_new"
require "./finish_restore_in_place"
require "../vms/repository"
require "./backups"
require "./naming"
require "./manifest"
require "./store"
require "./schedules"
require "./s3_targets"
require "./due"
require "./retention"
require "./drill_leftovers"
require "./disk"
require "./scratch_space"
require "./qemu_img"
require "./netplan"
require "../os_profiles"
require "../mac_address"
require "./pruner"
require "./chain"
require "../vms/vlans"
require "../vms/networking"
require "../vms/names"
require "../vms/created_with"
require "../vms/intake"
require "../vms/moving"
require "../vms/limits"
require "../vms/service/config"

module Hotdish
  module Backups
    module Service
      NAME_PATTERN   = VMs::Names::PATTERN
      STREAM_FEATURE = "backup_stream"

      def self.backup_now(vm : VMs::VM, actor : Audit::Actor, kind : String = "manual") : Int64
        Commands::BackUp.new(vm, actor, kind).call
      end

      def self.restore(backup_id : Int64, mode : String, confirm : String?, new_name : String?, actor : Audit::Actor, host_id : Int64? = nil, address : String? = nil) : Int64
        Commands::Restore.new(backup_id, mode, confirm, new_name, actor, host_id, address).call
      end

      def self.run_drill(vm : VMs::VM, actor : Audit::Actor = Audit::Actor.system) : Int64?
        Commands::StartDrill.new(vm, actor).call
      end

      def self.drill_request(vm : VMs::VM, backup : Backup, host : Host, name : String) : HostTypes::RestoreRequest
        RestoreRequests.new.drill_request(vm, backup, host, name)
      end

      CANCELLABLE = {"backup", "restore", "drill", "db_backup"}

      def self.cancel(job_id : Int64, actor : Audit::Actor) : Bool
        job = Jobs.find(job_id)
        raise NotFound.new("job #{job_id} isn't a backup, restore or drill job") unless job && CANCELLABLE.includes?(job.kind)
        cancelled = Jobs.cancel(job_id)
        Audit.record("backup.cancel", actor, target: "job:#{job_id}", details: {"accepted" => cancelled.to_s})
        cancelled
      end

      def self.list(vm_id : Int64) : Array(Backup)
        Store.backups_for(vm_id)
      end

      def self.last_and_next(vm_id : Int64) : {Int64?, Int64?}
        Queries::LastAndNext.new.last_and_next(vm_id)
      end

      def self.last_and_next_all(vm_ids : Array(Int64)) : Hash(Int64, {Int64?, Int64?})
        Queries::LastAndNext.new.last_and_next_all(vm_ids)
      end

      def self.drills(vm_id : Int64) : Array(Drill)
        Store.drills(vm_id)
      end

      def self.valid_name?(name : String) : Bool
        VMs::Names.valid?(name)
      end

      def self.chain_for(backup : Backup, host : Host) : Array(HostTypes::ChainPiece)
        RestoreRequests.new.chain_for(backup, host)
      end

      def self.data_disk_gb(vm_id : Int64) : Int64
        BackupRequirements.new.data_disk_gb(vm_id)
      end

      def self.restore_disks(backup : Backup) : Array(HostTypes::RestoreDisk)
        ManifestFacts.new.restore_disks(backup)
      end

      def self.manifest_disks(backup : Backup) : Array(Manifest::DiskEntry)
        ManifestFacts.new.manifest_disks(backup)
      end

      def self.scratch_needed(host : Host, vm : VMs::VM) : Int64
        BackupRequirements.new.scratch_needed(host, vm)
      end

      ISO_IMAGE_NAMES = Set{"iso", "iso-arm64"}

      def self.guest_network_for(image_id : Int64) : String
        GuestProfile.new.guest_network_for(image_id)
      end

      def self.expects_agent?(vm_id : Int64?, image_id : Int64) : Bool
        GuestProfile.new.expects_agent?(vm_id, image_id)
      end

      def self.run_backup(backup_id : Int64, vm_id : Int64?, actor : Audit::Actor, reporter : Jobs::Reporter) : Nil
        Commands::RunBackup.new(backup_id, vm_id, actor, reporter).call
      end

      def self.settle_backup(backup_id : Int64, vm_name : String, host_id : Int64, actor : Audit::Actor, & : -> HostTypes::BackupResult) : Nil
        FinishBackup.new.settle_backup(backup_id, vm_name, host_id, actor) { yield }
      end

      def self.after_backup(backup_id : Int64, vm_id : Int64, vm_name : String, actor : Audit::Actor, reporter : Jobs::Reporter) : Nil
        FinishBackup.new.after_backup(backup_id, vm_id, vm_name, actor, reporter)
      end

      def self.run_drill_job(drill_id : Int64, vm_id : Int64?, name : String, actor : Audit::Actor, reporter : Jobs::Reporter) : Nil
        Commands::RunDrill.new(drill_id, vm_id, name, actor, reporter).call
      end

      def self.in_place_request(vm : VMs::VM, backup : Backup, host : Host) : HostTypes::RestoreRequest
        RestoreRequests.new.in_place_request(vm, backup, host)
      end

      def self.run_restore_in_place(backup_id : Int64, vm_id : Int64?, vm_name : String, actor : Audit::Actor, reporter : Jobs::Reporter) : Nil
        Commands::RunRestoreInPlace.new(backup_id, vm_id, vm_name, actor, reporter).call
      end

      def self.record_restored(vm_id : Int64, backup : Backup) : Nil
        RestoreInventory.new.record_restored(vm_id, backup)
      end

      def self.new_request(vm : VMs::VM, backup : Backup, host : Host, address : VMs::IpPool::Address, ipv6 : VMs::IpPool::Address?) : HostTypes::RestoreRequest
        RestoreRequests.new.new_request(vm, backup, host, address, ipv6)
      end

      def self.with_urls(request : HostTypes::RestoreRequest, source : HostTypes::S3Target, size_bytes : Int64, reporter : Jobs::Reporter) : HostTypes::RestoreRequest
        PresignedRestore.new.with_urls(request, source, size_bytes, reporter)
      end

      def self.redacting(request : HostTypes::RestoreRequest, &)
        PresignedRestore.new.redacting(request) { yield }
      end

      def self.run_restore_new(vm_id : Int64?, name : String, backup_id : Int64, main : VMs::IpPool::Address?, ipv6 : VMs::IpPool::Address?, actor : Audit::Actor, reporter : Jobs::Reporter) : Nil
        Commands::RunRestoreAsNew.new(vm_id, name, backup_id, main, ipv6, actor, reporter).call
      end
    end
  end
end
