module Hotdish
  module Backups
    class ManifestFacts
      def manifest_extra(vm : VMs::VM) : Hash(String, String)
        extra = {} of String => String
        if ip = vm.ip_address
          extra["ip"] = ip
        end
        image = Hotdish.db.reader.query_one?("SELECT name FROM images WHERE id = ?", vm.image_id, as: String)
        extra["image"] = image if image
        osinfo = Hotdish.db.reader.query_one?("SELECT osinfo FROM images WHERE id = ?", vm.image_id, as: String)
        extra["osinfo"] = osinfo if osinfo
        scripts = [] of String
        scripts << "baseline" if vm.baseline
        scripts.concat(Hotdish.db.reader.query_all(<<-SQL, vm.id, as: String))
          SELECT s.name FROM vm_scripts vs JOIN scripts s ON s.id = vs.script_id WHERE vs.vm_id = ? ORDER BY vs.position
          SQL
        extra["script"] = scripts.join(", ") unless scripts.empty?
        extra["vcpus"] = vm.vcpus.to_s
        extra["ram_mb"] = vm.ram_mb.to_s
        extra["disk_gb"] = vm.disk_gb.to_s
        held = VMs::IpPool.addresses_for(vm.id)
        extra["ipv4_count"] = held.count { |entry| !entry.ipv6? }.to_s
        extra["ipv6_count"] = held.count(&.ipv6?).to_s
        limits = VMs::Limits.for(vm.id)
        extra["limits"] = limits.to_json unless limits.none?
        extra
      end

      def expected(backup : Backup) : {String, Int64, Int64, Int64}
        sha256 = backup.sha256 || raise Error.new("backup #{backup.id} has no recorded checksum, so it can't be restored")
        size = backup.size_bytes || raise Error.new("backup #{backup.id} has no recorded size, so it can't be restored")
        text = backup.manifest || raise Error.new("backup #{backup.id} has no recorded manifest, so it can't be restored")
        parsed = begin
          JSON.parse(text)
        rescue JSON::ParseException
          raise Error.new("backup #{backup.id} has an unreadable manifest, so it can't be restored")
        end
        virtual_size = parsed["source_disk_virtual_size"]?.try(&.as_i64?)
        source_bytes = parsed["source_disk_bytes"]?.try(&.as_i64?)
        raise Error.new("backup #{backup.id} has no recorded disk size, so it can't be restored") unless virtual_size && source_bytes
        {sha256, size, virtual_size, source_bytes}
      end

      def manifest_disks(backup : Backup) : Array(Manifest::DiskEntry)
        text = backup.manifest || return [] of Manifest::DiskEntry
        list = JSON.parse(text)["disks"]?.try(&.as_a?) || return [] of Manifest::DiskEntry
        list.map { |item| Manifest::DiskEntry.from_json(item.to_json) }
      rescue JSON::ParseException | JSON::SerializableError
        raise Error.new("backup #{backup.id} lists its extra disks in a way Hot Dish can't read, so it can't be used")
      end

      def restore_disks(backup : Backup) : Array(HostTypes::RestoreDisk)
        manifest_disks(backup).map do |entry|
          HostTypes::RestoreDisk.new(entry.name, entry.object, entry.sha256, entry.size_bytes, entry.virtual_size, entry.source_bytes)
        end
      end

      def gb_for(bytes : Int64) : Int64
        {(bytes + GIB - 1) // GIB, 1_i64}.max
      end
    end
  end
end
