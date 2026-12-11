require "../../monitoring/monitoring"

module Hotdish
  module Web
    module Presenters
      record DiskUse,
        name : String,
        filesystems : Array(HostTypes::GuestFilesystem),
        checked_at : Int64?,
        host_bytes : Int64?,
        provisioned_bytes : Int64,
        note : String?,
        limit : Float64 do
        def fullest : HostTypes::GuestFilesystem?
          filesystems.max_by?(&.percent)
        end

        def over?(filesystem : HostTypes::GuestFilesystem) : Bool
          filesystem.percent > limit
        end
      end

      record HostDiskTotals, host_bytes : Int64, provisioned_bytes : Int64, free_bytes : Int64?, mount : String?

      module DiskUsePresenter
        GB = 1024_i64 * 1024 * 1024

        def self.limit : Float64
          rule = Monitoring::Rules.find("vm_disk")
          rule.try(&.threshold) || Monitoring::Engine::DEFAULT_VM_DISK
        end

        def self.for(vm : Hotdish::VMs::VM, provisioned_gb : Int64, running : Bool, limit : Float64 = self.limit) : DiskUse
          guest = Monitoring.store.guest_disks(vm.host_id, vm.name)
          host_bytes = Monitoring.store.host_disk(vm.host_id, vm.name).try(&.bytes)
          agent = Monitoring.store.agent_state(vm.host_id, vm.name)
          filesystems = guest.try(&.filesystems) || [] of HostTypes::GuestFilesystem
          DiskUse.new(vm.name, filesystems, guest.try(&.at), host_bytes, provisioned_gb * GB, note(guest, running, agent), limit)
        end

        def self.note(guest : Monitoring::Store::GuestDisks?, running : Bool, agent : Monitoring::Store::AgentState?) : String?
          if guest.nil?
            return "Hot Dish reads this from inside the VM while it's running." unless running
            return "The guest agent isn't answering, so Hot Dish can't see inside the VM." if agent && !agent.responsive
            return "Not read yet. Hot Dish asks the guest agent once a minute."
          end
          filesystems = guest.filesystems
          return "The guest agent in this VM doesn't report filesystem sizes. qemu-guest-agent 3.0 or newer does." if filesystems.nil?
          return "The guest agent didn't report any filesystems." if filesystems.empty?
          nil
        end

        def self.totals(uses : Array(DiskUse), stats : HostTypes::HostStats?) : HostDiskTotals
          disk = stats.try { |current| holding(current.disks) }
          HostDiskTotals.new(uses.sum(0_i64) { |use| use.host_bytes || 0_i64 }, uses.sum(0_i64, &.provisioned_bytes), disk.try { |found| found.total_bytes - found.used_bytes }, disk.try(&.mount))
        end

        def self.holding(disks : Array(HostTypes::DiskUsage), path : String = Paths.disks) : HostTypes::DiskUsage?
          disks.select { |disk| path == disk.mount || path.starts_with?(disk.mount.rstrip('/') + "/") }.max_by?(&.mount.size)
        end
      end
    end
  end
end
