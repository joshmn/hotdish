module Hotdish
  module VMs
    class ImportInventory
      def import_spec(host : Host, candidate : Import::Candidate) : HostTypes::ImportSpec
        name = candidate.name
        disks = candidate.look.disks.map_with_index do |disk, index|
          path = index == 0 ? Paths.disk(name) : Paths.data_disk(name, data_disk_name(disk))
          HostTypes::ImportDiskSpec.new(disk.target, path, disk.bytes, disk.in_place ? disk.source : nil)
        end
        HostTypes::ImportSpec.new(name, candidate.look.info.uuid, disks, Settings.bool("vm.watchdog"), HostDefaults.return_memory?(host.id), Settings.int("vm.import_copy_mib").to_i)
      end

      private def data_disk_name(disk : HostTypes::ImportDisk) : String
        serial = disk.serial
        serial && serial.matches?(Backups::DomainXml::DATA_DISK_NAME) ? serial : disk.target
      end

      def insert_import(host : Host, candidate : Import::Candidate, username : String) : Int64
        look = candidate.look
        image = candidate.image || raise ValidationError.new("#{candidate.name} has no operating system Hot Dish can manage")
        mac = candidate.mac || raise ValidationError.new("#{candidate.name} has no network card on the host's bridge")
        primary = look.disks.first
        report = {"os" => look.os_name, "disks" => look.disks.map(&.source), "notes" => candidate.notes, "addresses" => candidate.addresses}.to_json
        Hotdish.db.transaction do |conn|
          raise ValidationError.new("there's already a VM named #{candidate.name}") if conn.query_one?("SELECT 1 FROM vms WHERE name = ?", candidate.name, as: Int32)
          row = Repository::NewVM.new(
            host_id: host.id, name: candidate.name, mac: mac, image_id: image.id,
            vcpus: look.info.vcpus, ram_mb: look.info.max_memory_kb // 1024, disk_gb: gigabytes(primary.bytes),
            baseline: false, protected: true, username: username, uuid: look.info.uuid,
            origin: "imported", import_report: report, network_managed: false
          )
          id = Repository.new(conn).insert(row)
          CreatedWith.record(conn, id)
          Limits.store(conn, id, HostTypes::VmLimits.new)
          conn.exec(Backups::Schedule::INSERT_SQL, id)
          look.disks.skip(1).each do |disk|
            conn.exec("INSERT INTO vm_disks (vm_id, name, target, size_gb, formatted) VALUES (?, ?, ?, ?, 1)", id, data_disk_name(disk), disk.target, gigabytes(disk.bytes))
          end
          candidate.bare_addresses.each_with_index do |address, index|
            row = conn.query_one?("SELECT i.id FROM ips i JOIN subnets s ON s.id = i.subnet_id WHERE s.host_id = ? AND i.address = ? AND i.state IN ('free', 'excluded')", host.id, address, as: Int64)
            raise ValidationError.new("#{address} isn't free on #{host.name} anymore, look again") unless row
            conn.exec("UPDATE ips SET state = 'reserved', vm_id = ?, is_primary = ?, updated_at = unixepoch() WHERE id = ?", id, index == 0 ? 1 : 0, row)
          end
          id
        end
      rescue error : SQLite3::Exception
        raise ValidationError.new("Hot Dish already has a VM with the name or network card of #{candidate.name}") if VMs.unique_violation?(error)
        raise error
      end

      private def gigabytes(bytes : Int64) : Int64
        Math.max(1_i64, (bytes + Service::GIB - 1) // Service::GIB)
      end
    end
  end
end
