require "./destinations"

module Hotdish
  module Backups
    module Copies
      alias Copy = HostTypes::BackupCopy

      def self.plan(conn : DB::Connection, id : Int64, targets : Array(HostTypes::BackupTarget)) : Nil
        targets.each do |target|
          conn.exec("INSERT INTO backup_copies VALUES (?, ?, 'running')", id, target.id)
        end
      end

      def self.ids(id : Int64, status : String? = nil) : Array(Int64)
        rows = Hotdish.db.reader.query_all("SELECT destination_id, status FROM backup_copies WHERE backup_id = ? ORDER BY destination_id", id, as: {Int64, String})
        return (status.nil? || status == "succeeded") ? [0_i64] : [] of Int64 if rows.empty?
        rows.select { |_, state| !status || status == state }.map(&.first)
      end

      def self.validate(conn : DB::Connection, id : Int64, copies : Array(Copy)) : Nil
        expected = conn.query_all("SELECT destination_id FROM backup_copies WHERE backup_id = ? ORDER BY destination_id", id, as: Int64)
        expected = [0_i64] if expected.empty?
        return if expected == [0_i64] && copies.empty?
        unless copies.map(&.id).sort! == expected && copies.any?(&.success)
          raise Error.new("the backup result doesn't match the requested destinations")
        end
      end

      def self.record(conn : DB::Connection, id : Int64, copies : Array(Copy)) : Nil
        if copies.empty?
          conn.exec("UPDATE backup_copies SET status = 'succeeded' WHERE backup_id = ? AND destination_id = 0", id)
          return
        end
        copies.each do |copy|
          conn.exec("INSERT OR REPLACE INTO backup_copies VALUES (?, ?, ?)", id, copy.id, copy.success ? "succeeded" : "failed")
        end
      end

      def self.targets(backup : Backup, status : String? = nil) : Array(HostTypes::BackupTarget)
        ids(backup.id, status).map { |id| Destinations.resolve(id, backup.kind == "database" ? nil : backup.host_id) }
      end

      def self.source(backup : Backup, probe : Bool = false) : HostTypes::BackupTarget
        choices = ids(backup.id, "succeeded")
        failure = nil.as(::Exception?)
        choices.each do |id|
          target = Destinations.resolve(id, backup.host_id)
          if probe && choices.size > 1
            client = Storage.new(target)
            next unless client.head(backup.object_prefix + Naming::MANIFEST_OBJECT)
            next unless client.head(backup.object_prefix + Naming::DOMAIN_OBJECT)
            next unless client.head(backup.object_prefix + Naming::DISK_OBJECT) == backup.size_bytes
            next unless ManifestFacts.new.manifest_disks(backup).all? { |disk| disk.object.matches?(Naming::DATA_DISK_OBJECT) && client.head(backup.object_prefix + disk.object) == disk.size_bytes }
            next unless Chain.earlier_pieces(backup).all? { |piece| Checkpoints.stored?(client, piece) }
          end
          return target
        rescue ex
          failure = ex
        end
        raise Unavailable.new(failure.try(&.message) || "no available copy of backup #{backup.id}")
      end

      def self.last_good_ids(vm_id : Int64) : Array(Int64)
        latest = Store.latest_success(vm_id) || return [] of Int64
        ids(latest.id, "failed").compact_map do |destination_id|
          Hotdish.db.reader.query_one?(<<-SQL, vm_id, destination_id, as: Int64)
            SELECT b.id FROM backups b LEFT JOIN backup_copies c ON b.id = c.backup_id
            WHERE b.vm_id = ? AND b.status = 'succeeded' AND COALESCE(c.destination_id, 0) = ?
              AND (c.status IS NULL OR c.status = 'succeeded')
            ORDER BY b.started_at DESC, b.id DESC LIMIT 1
            SQL
        end
      end

      def self.warning(id : Int64) : String?
        names = Hotdish.db.reader.query_all("SELECT name FROM backup_destinations d JOIN backup_copies c ON d.id = c.destination_id WHERE c.backup_id = ? AND c.status = 'failed'", id, as: String)
        "backup #{id} is missing a copy on #{names.join(", ")}" unless names.empty?
      end

      def self.labels(vm_id : Int64) : Hash(Int64, Array(String))
        result = {} of Int64 => Array(String)
        Hotdish.db.reader.query("SELECT c.backup_id, d.name, c.status FROM backup_copies c JOIN backup_destinations d ON d.id = c.destination_id JOIN backups b ON b.id = c.backup_id WHERE b.vm_id = ? AND b.status = 'succeeded' ORDER BY d.id", vm_id) do |rs|
          rs.each do
            id, name, state = rs.read(Int64), rs.read(String), rs.read(String)
            (result[id] ||= [] of String) << (state == "succeeded" ? name : "#{name} (#{state})")
          end
        end
        result
      end
    end
  end
end
