module Hotdish
  module Backups
    class RestoreInventory
      def record_restored(vm_id : Int64, backup : Backup) : Nil
        record_restored_disks(vm_id, backup)
        Hotdish.db.writer.exec("UPDATE vm_iso_installs SET ejected_at = unixepoch() WHERE vm_id = ? AND ejected_at IS NULL", vm_id)
      end

      def record_restored_disks(vm_id : Int64, backup : Backup) : Nil
        ManifestFacts.new.manifest_disks(backup).each do |entry|
          Hotdish.db.writer.exec(<<-SQL, vm_id, entry.name, entry.target, ManifestFacts.new.gb_for(entry.virtual_size))
            INSERT INTO vm_disks (vm_id, name, target, size_gb) VALUES (?, ?, ?, ?)
            ON CONFLICT (vm_id, name) DO UPDATE SET size_gb = excluded.size_gb, updated_at = unixepoch()
            SQL
        end
      end
    end
  end
end
