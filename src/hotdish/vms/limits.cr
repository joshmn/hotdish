require "json"
require "../host"
require "../settings"
require "./errors"

module Hotdish
  module VMs
    module Limits
      record Field, key : String, label : String, unit : String, max : Int32, help : String

      FIELDS = [
        Field.new("disk_read_mbps", "Disk read speed", "MB/s", 100_000, "Caps how fast the VM can read from its disk."),
        Field.new("disk_write_mbps", "Disk write speed", "MB/s", 100_000, "Caps how fast the VM can write to its disk."),
        Field.new("disk_read_iops", "Disk reads", "operations per second", 1_000_000, "Caps how many separate reads the VM can make each second. Databases care about this one more than raw speed."),
        Field.new("disk_write_iops", "Disk writes", "operations per second", 1_000_000, "Caps how many separate writes the VM can make each second."),
        Field.new("net_in_mbit", "Download speed", "Mbit/s", 100_000, "Caps traffic coming into the VM. 100 Mbit/s is about 12 MB/s."),
        Field.new("net_in_burst_mb", "Download burst", "MB", 10_000, "How much can come in at full speed before the download cap kicks in. Needs a download speed."),
        Field.new("net_out_mbit", "Upload speed", "Mbit/s", 100_000, "Caps traffic going out of the VM."),
        Field.new("net_out_burst_mb", "Upload burst", "MB", 10_000, "How much can go out at full speed before the upload cap kicks in. Needs an upload speed."),
      ]

      def self.setting_key(field : String) : String
        "vm.limit_#{field}"
      end

      def self.from_hash(values : Hash(String, Int32)) : HostTypes::VmLimits
        HostTypes::VmLimits.new(
          disk_read_mbps: values["disk_read_mbps"]? || 0,
          disk_write_mbps: values["disk_write_mbps"]? || 0,
          disk_read_iops: values["disk_read_iops"]? || 0,
          disk_write_iops: values["disk_write_iops"]? || 0,
          net_in_mbit: values["net_in_mbit"]? || 0,
          net_out_mbit: values["net_out_mbit"]? || 0,
          net_in_burst_mb: values["net_in_burst_mb"]? || 0,
          net_out_burst_mb: values["net_out_burst_mb"]? || 0,
        )
      end

      def self.to_hash(limits : HostTypes::VmLimits) : Hash(String, Int32)
        {
          "disk_read_mbps"   => limits.disk_read_mbps,
          "disk_write_mbps"  => limits.disk_write_mbps,
          "disk_read_iops"   => limits.disk_read_iops,
          "disk_write_iops"  => limits.disk_write_iops,
          "net_in_mbit"      => limits.net_in_mbit,
          "net_in_burst_mb"  => limits.net_in_burst_mb,
          "net_out_mbit"     => limits.net_out_mbit,
          "net_out_burst_mb" => limits.net_out_burst_mb,
        }
      end

      def self.defaults : HostTypes::VmLimits
        from_hash(FIELDS.to_h { |field| {field.key, Settings.int(setting_key(field.key)).clamp(0, field.max)} })
      end

      def self.validate!(limits : HostTypes::VmLimits) : HostTypes::VmLimits
        values = to_hash(limits)
        FIELDS.each do |field|
          value = values[field.key]
          raise ValidationError.new("#{field.label} can't be negative") if value < 0
          raise ValidationError.new("#{field.label} can't be more than #{field.max} #{field.unit}") if value > field.max
        end
        raise ValidationError.new("set a download speed before setting a download burst") if limits.net_in_burst_mb > 0 && limits.net_in_mbit == 0
        raise ValidationError.new("set an upload speed before setting an upload burst") if limits.net_out_burst_mb > 0 && limits.net_out_mbit == 0
        limits
      end

      def self.for(vm_id : Int64) : HostTypes::VmLimits
        text = Hotdish.db.reader.query_one?("SELECT limits FROM vms WHERE id = ?", vm_id, as: String?)
        parse(text)
      end

      def self.for_name(name : String) : HostTypes::VmLimits
        text = Hotdish.db.reader.query_one?("SELECT limits FROM vms WHERE name = ?", name, as: String?)
        parse(text)
      end

      def self.parse(text : String?) : HostTypes::VmLimits
        return HostTypes::VmLimits.new if text.nil? || text.empty?
        HostTypes::VmLimits.from_json(text)
      rescue JSON::ParseException | JSON::SerializableError
        HostTypes::VmLimits.new
      end

      def self.store(conn : DB::Connection, vm_id : Int64, limits : HostTypes::VmLimits) : Nil
        conn.exec("UPDATE vms SET limits = ? WHERE id = ?", limits.none? ? nil : limits.to_json, vm_id)
      end

      def self.save(vm_id : Int64, limits : HostTypes::VmLimits) : Nil
        Hotdish.db.writer.exec("UPDATE vms SET limits = ?, updated_at = unixepoch() WHERE id = ?", limits.none? ? nil : limits.to_json, vm_id)
      end

      def self.check_host!(host : Host, limits : HostTypes::VmLimits) : Nil
        return if limits.none?
        raise Error.new("update #{host.name} first, its agent is too old to set the speed limits from Defaults") unless host.sets_vm_limits?
        problem = host.shaping.problem(host.name, limits)
        raise Error.new("#{problem}. Set that speed limit to 0 under Defaults, Speed limits for new VMs, or add those kernel modules on #{host.name}") if problem
      end

      def self.check_shaping!(host : Host, limits : HostTypes::VmLimits) : Nil
        problem = host.shaping.problem(host.name, limits)
        raise Error.new("#{problem}. Set that speed limit to 0. Disk limits still work") if problem
      end

      def self.copy(from_vm_id : Int64, to_vm_id : Int64) : Nil
        Hotdish.db.writer.exec("UPDATE vms SET limits = (SELECT limits FROM vms WHERE id = ?) WHERE id = ?", from_vm_id, to_vm_id)
      end

      def self.reapply(host : Host, vm_id : Int64, reporter : Jobs::Reporter) : Nil
        row = Hotdish.db.reader.query_one?("SELECT name, mac, limits FROM vms WHERE id = ?", vm_id, as: {String, String, String?})
        return unless row
        name, mac, text = row
        limits = parse(text)
        begin
          return if limits.none? && !host.sets_vm_limits?
          support = host.shaping
          if problem = support.problem(host.name, limits)
            limits = limits.within(support)
            save(vm_id, limits)
            reporter.log("dropped #{name}'s network speed limits: #{problem}. The disk limits are kept")
          end
          host.set_vm_limits(name, mac, limits)
          reporter.log(limits.none? ? "#{name} has no speed limits" : "set #{name}'s speed limits: #{describe(limits).join(", ")}")
        rescue error : Host::Error
          reporter.log("couldn't set #{name}'s speed limits on #{host.name}: #{error.message}. Set them again on its Settings tab")
        end
      end

      def self.describe(limits : HostTypes::VmLimits) : Array(String)
        lines = [] of String
        lines << "disk reads up to #{limits.disk_read_mbps} MB/s" if limits.disk_read_mbps > 0
        lines << "disk writes up to #{limits.disk_write_mbps} MB/s" if limits.disk_write_mbps > 0
        lines << "#{limits.disk_read_iops} disk reads per second" if limits.disk_read_iops > 0
        lines << "#{limits.disk_write_iops} disk writes per second" if limits.disk_write_iops > 0
        lines << network_text("downloads", limits.net_in_mbit, limits.net_in_burst_mb) if limits.net_in_mbit > 0
        lines << network_text("uploads", limits.net_out_mbit, limits.net_out_burst_mb) if limits.net_out_mbit > 0
        lines
      end

      def self.summary(limits : HostTypes::VmLimits) : String
        lines = describe(limits)
        return "None" if lines.empty?
        text = lines.join(", ")
        text[0].upcase + text[1..]
      end

      private def self.network_text(what : String, mbit : Int32, burst_mb : Int32) : String
        burst_mb > 0 ? "#{what} up to #{mbit} Mbit/s after a #{burst_mb} MB burst" : "#{what} up to #{mbit} Mbit/s"
      end
    end
  end
end
