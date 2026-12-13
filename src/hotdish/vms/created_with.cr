require "json"
require "../settings"
require "../version"
require "./host_defaults"

module Hotdish
  module VMs
    module CreatedWith
      LABELS = {
        "vm.username"                    => "Username",
        "vm.image"                       => "Base image",
        "vm.vcpus"                       => "vCPUs",
        "vm.ram_mb"                      => "RAM (MB)",
        "vm.disk_gb"                     => "Disk (GB)",
        "vm.dns"                         => "DNS servers",
        "vm.baseline_default"            => "Apply the guest baseline by default",
        "vm.watchdog"                    => "Restart the VM if it freezes",
        "vm.cpu_mode"                    => "CPU model",
        "host.return_memory"             => "Give freed memory back to the host",
        "vm.limit_disk_read_mbps"        => "Disk read speed limit (MB/s)",
        "vm.limit_disk_write_mbps"       => "Disk write speed limit (MB/s)",
        "vm.limit_disk_read_iops"        => "Disk read limit (reads per second)",
        "vm.limit_disk_write_iops"       => "Disk write limit (writes per second)",
        "vm.limit_net_in_mbit"           => "Download speed limit (Mbit/s)",
        "vm.limit_net_in_burst_mb"       => "Download burst (MB)",
        "vm.limit_net_out_mbit"          => "Upload speed limit (Mbit/s)",
        "vm.limit_net_out_burst_mb"      => "Upload burst (MB)",
        "capacity.disk_overcommit"       => "Disk overcommit ratio",
        "capacity.disk_min_free_percent" => "Minimum free disk (%)",
        "capacity.ram_reserve_mb"        => "RAM reserved for the host (MB)",
        "capacity.ram_overcommit"        => "RAM overcommit ratio",
        "capacity.vcpu_ratio"            => "vCPU to core ratio",
        "backup.frequency"               => "Back up",
        "backup.weekday"                 => "Backup day (0 is Sunday)",
        "backup.hour"                    => "Backup hour",
        "backup.keep_daily"              => "Keep daily backups",
        "backup.keep_weekly"             => "Keep weekly backups",
        "backup.keep_monthly"            => "Keep monthly backups",
        "backup.max_age_days"            => "Delete backups older than (days)",
        "backup.max_size_gb"             => "Most backup space per VM (GB)",
        "backup.full_every_days"         => "Take a full backup every (days)",
        "backup.copy_method"             => "How backups get to S3",
      }

      def self.snapshot(host_id : Int64? = nil) : String
        values = LABELS.keys.reject { |key| key.starts_with?("host.") }.to_h { |key| {key, Settings.string(key)} }
        if host_id
          values["vm.cpu_mode"] = HostDefaults.cpu_mode(host_id)
          values["host.return_memory"] = HostDefaults.return_memory?(host_id).to_s
        end
        values["version"] = VERSION
        values.to_json
      end

      def self.record(conn : DB::Connection, vm_id : Int64) : Nil
        host_id = conn.query_one?("SELECT host_id FROM vms WHERE id = ?", vm_id, as: Int64?)
        conn.exec("UPDATE vms SET created_with = ? WHERE id = ?", snapshot(host_id), vm_id)
      end

      def self.for(vm_id : Int64) : Hash(String, String)?
        text = Hotdish.db.reader.query_one?("SELECT created_with FROM vms WHERE id = ?", vm_id, as: String?)
        return nil if text.nil? || text.empty?
        Hash(String, String).from_json(text)
      rescue JSON::ParseException
        nil
      end
    end
  end
end
