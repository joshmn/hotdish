require "./pipeline/backup"
require "./pipeline/streamed_copy"
require "./pipeline/host_copy"
require "./pipeline/manifest_extra"
require "./pipeline/copy_job"
require "./pipeline/restore"
require "./pipeline/restore_in_place"
require "./pipeline/restore_as_new"
require "./pipeline/restore_drill"
require "./pipeline/domain_setup"
require "./pipeline/agent_wait"
require "./backups"
require "./naming"
require "./manifest"
require "./job_info"
require "./domain_xml"
require "./backup_xml"
require "./virsh"
require "./child"
require "./hashing_writer"
require "./transfer"
require "./restore_downloader"
require "./disk"
require "./qemu_img"
require "./netplan"
require "./restore_network"
require "../mac_address"
require "./hooks"
require "./checkpoints"
require "../local_host/traffic_control"
require "../local_host/network_xml"
require "../disk_owner"
require "./scratch_space"
require "./disk_export"
require "../rescue_state"

module Hotdish
  module Backups
    module LocalPipeline
      PREVIOUS_SUFFIX = ".pre-restore"
      DRILL_NETWORK   = "hotdish-drill"
      DRILL_BRIDGE    = "hdrill0"

      def self.backup(request : HostTypes::BackupRequest, reporter : Jobs::Reporter) : HostTypes::BackupResult
        Pipeline::Backup.new(request, reporter).call
      end

      def self.inferred_extra(domain_xml : String, virtual_size : Int64) : Hash(String, String)
        Pipeline::ManifestExtra.new.inferred_extra(domain_xml, virtual_size)
      end

      def self.restore(request : HostTypes::RestoreRequest, reporter : Jobs::Reporter) : Nil
        Pipeline::Restore.new(request, reporter).call
      end
    end
  end
end
