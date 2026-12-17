require "./disk_repository"
require "./commands/add_disk"
require "./commands/grow_disk"
require "./commands/remove_disk"
require "./commands/format_disk"
require "./disk_guard"
require "./disk_filesystem"
require "json"
require "./service"
require "./guest_os"
require "./iso_installs"
require "./guest_scripts/disk_format"
require "./guest_scripts/disk_grow"
require "./guest_scripts/disk_release"
require "../data_disk_names"
require "../backups/chain_reset"

module Hotdish
  module VMs
    module Disks
      MAX_DISKS   =         8
      MAX_SIZE_GB = 65536_i64

      record Disk,
        id : Int64,
        vm_id : Int64,
        name : String,
        target : String,
        size_gb : Int64,
        formatted : Bool,
        pending_start : Bool,
        created_at : Int64 do
        include JSON::Serializable

        def by_id : String
          DataDiskNames.by_id(name)
        end

        def device : String
          "/dev/#{target}"
        end

        def mount_point : String
          DataDiskNames.mount_point(name)
        end
      end

      record Outcome, disk : Disk, message : String

      COLUMNS = "id, vm_id, name, target, size_gb, formatted, pending_start, created_at"

      XFS_FAMILIES = Set{"almalinux", "rocky"}
      AUTO         = "auto"

      def self.refuse_moving!(vm : VM) : Nil
        DiskGuard.new.refuse_moving!(vm)
      end

      def self.list(vm_id : Int64) : Array(Disk)
        DiskRepository.new.list(vm_id)
      end

      def self.find?(vm_id : Int64, name : String) : Disk?
        DiskRepository.new.find?(vm_id, name)
      end

      def self.total_gb(vm_id : Int64) : Int64
        DiskRepository.new.total_gb(vm_id)
      end

      def self.totals : Hash(Int64, Int64)
        DiskRepository.new.totals
      end

      def self.add(vm : VM, name : String?, size_gb : Int64?, actor : Audit::Actor) : Outcome
        Commands::AddDisk.new(vm, name, size_gb, actor).call
      end

      def self.grow(vm : VM, name : String, size_gb : Int64?, actor : Audit::Actor) : Outcome
        Commands::GrowDisk.new(vm, name, size_gb, actor).call
      end

      def self.remove(vm : VM, name : String, typed : String?, actor : Audit::Actor) : Nil
        Commands::RemoveDisk.new(vm, name, typed, actor).call
      end

      def self.format(vm : VM, name : String, actor : Audit::Actor) : Outcome
        Commands::FormatDisk.new(vm, name, actor).call
      end

      def self.filesystem_for(vm : VM) : String
        DiskFilesystem.new.filesystem_for(vm)
      end

      def self.format_refusal(vm : VM) : String?
        DiskFilesystem.new.format_refusal(vm)
      end

      def self.format_steps(name : String, filesystem : String = "ext4") : Array(String)
        DiskFilesystem.new.format_steps(name, filesystem)
      end

      def self.manual_grow(vm : VM, disk : Disk) : String
        DiskFilesystem.new.manual_grow(vm, disk)
      end
    end
  end
end
