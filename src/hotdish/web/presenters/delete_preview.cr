require "json"
require "../../vms/vm"
require "../../vms/disks"
require "../../vms/ip_pool"
require "../../backups/store"
require "../../snapshots/service"
require "../../tailscale/tailscale"

module Hotdish
  module Web
    module Presenters
      module DeletePreview
        record Disk, name : String, size_gb : Int64 do
          include JSON::Serializable
        end

        record SnapshotSummary, count : Int32, newest : String?, newest_at : Int64? do
          include JSON::Serializable
        end

        record TailscaleInfo, ip : String?, removed : Bool do
          include JSON::Serializable
        end

        record BackupSummary, count : Int32, bytes : Int64, newest_at : Int64? do
          include JSON::Serializable
        end

        record Preview,
          name : String,
          host : String,
          disks : Array(Disk),
          snapshots : SnapshotSummary?,
          addresses : Array(String),
          tailscale : TailscaleInfo?,
          backups : BackupSummary do
          include JSON::Serializable
        end

        def self.build(vm : VMs::VM, host_name : String) : Preview
          disks = [Disk.new("main", vm.disk_gb)] + VMs::Disks.list(vm.id).map { |disk| Disk.new(disk.name, disk.size_gb) }
          succeeded = Hotdish::Backups::Store.succeeded(vm.id)
          backups = BackupSummary.new(succeeded.size, succeeded.sum(0_i64, &.total_bytes), succeeded.first?.try { |backup| backup.finished_at || backup.started_at })
          Preview.new(vm.name, host_name, disks, snapshots(vm), VMs::IpPool.addresses_for(vm.id).map(&.address), tailscale(vm), backups)
        end

        def self.snapshots(vm : VMs::VM) : SnapshotSummary?
          found = Hotdish::Snapshots::Service.list(vm)
          newest = found.max_by?(&.created_at)
          SnapshotSummary.new(found.size, newest.try { |snapshot| snapshot.description.presence || snapshot.name }, newest.try(&.created_at))
        rescue Host::Error | VMs::Error
          nil
        end

        def self.tailscale(vm : VMs::VM) : TailscaleInfo?
          return unless vm.tailscale_ip || vm.tailscale_device_id
          TailscaleInfo.new(vm.tailscale_ip, !Hotdish::Tailscale.client?.nil?)
        end
      end
    end
  end
end
