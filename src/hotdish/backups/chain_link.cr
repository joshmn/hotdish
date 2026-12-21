module Hotdish
  module Backups
    class ChainLink
      def chain_of(backup : Backup, limit : Int32 = 200) : Array(Backup)?
        members = [backup]
        seen = Set{backup.id}
        current = backup
        while current.incremental
          parent_id = current.parent_id || return nil
          return nil if members.size >= limit || seen.includes?(parent_id)
          parent = BackupRepository.new.backup(parent_id) || return nil
          return nil unless parent.succeeded? && parent.vm_id == backup.vm_id && parent.kind != "database"
          seen << parent_id
          members.unshift(parent)
          current = parent
        end
        members
      end

      def dependents(backup_id : Int64) : Array(Backup)
        Hotdish.db.reader.query_all("SELECT #{Backup::COLUMNS} FROM backups WHERE parent_id = ? AND status IN ('succeeded', 'running') ORDER BY started_at, id", backup_id) { |rs| Backup.from_rs(rs) }
      end

      def parents_for(vm_id : Int64) : Hash(Int64, Int64?)
        parents = {} of Int64 => Int64?
        Hotdish.db.reader.query("SELECT id, parent_id FROM backups WHERE vm_id = ? AND kind != 'database' AND status IN ('succeeded', 'running')", vm_id) do |rs|
          rs.each { parents[rs.read(Int64)] = rs.read(Int64?) }
        end
        parents
      end

      def running_parent_ids(vm_id : Int64) : Array(Int64)
        Hotdish.db.reader.query_all("SELECT parent_id FROM backups WHERE vm_id = ? AND status = 'running' AND parent_id IS NOT NULL", vm_id, as: Int64)
      end

      def reading_ids(vm_id : Int64) : Array(Int64)
        Hotdish.db.reader.query_all(<<-SQL, vm_id, as: Int64)
          SELECT b.id FROM backups b WHERE b.vm_id = ? AND (
            EXISTS (SELECT 1 FROM jobs j WHERE j.kind = 'restore' AND j.status IN ('queued', 'waiting', 'running') AND json_extract(j.params, '$.backup_id') = CAST(b.id AS TEXT))
            OR EXISTS (SELECT 1 FROM drills d WHERE d.backup_id = b.id AND d.status = 'running'))
          SQL
      end

      def in_use?(backup_id : Int64) : Bool
        jobs = Hotdish.db.reader.query_one(
          "SELECT COUNT(*) FROM jobs WHERE kind IN ('restore', 'backup_delete') AND status IN ('queued', 'waiting', 'running') AND json_extract(params, '$.backup_id') = ?",
          backup_id.to_s, as: Int64
        )
        drills = Hotdish.db.reader.query_one("SELECT COUNT(*) FROM drills WHERE backup_id = ? AND status = 'running'", backup_id, as: Int64)
        jobs + drills > 0
      end

      def deleting?(backup_id : Int64) : Bool
        Hotdish.db.reader.query_one("SELECT COUNT(*) FROM jobs WHERE kind = 'backup_delete' AND status IN ('queued', 'waiting', 'running') AND json_extract(params, '$.backup_id') = ?", backup_id.to_s, as: Int64) > 0
      end

      def plan_parent(backup_id : Int64, parent_prefix : String?) : Nil
        parent_id = parent_prefix.try { |prefix| BackupRepository.new.backup_for_prefix(prefix).try(&.id) }
        Hotdish.db.writer.exec("UPDATE backups SET parent_id = ? WHERE id = ? AND status = 'running'", parent_id, backup_id)
      end

      def link(id : Int64) : Bool
        row = BackupRepository.new.backup(id) || return false
        return true unless row.succeeded?
        text = row.manifest || return true
        manifest = begin
          Manifest.parse(text)
        rescue Error
          return true
        end
        if manifest.full?
          Hotdish.db.writer.exec("UPDATE backups SET parent_id = NULL, incremental = 0, checkpoint = ? WHERE id = ?", manifest.checkpoint, id)
          return true
        end
        problem = chain_problem(row, manifest)
        unless problem
          parent = BackupRepository.new.backup_for_prefix(manifest.parent.not_nil!).not_nil!
          Hotdish.db.writer.exec("UPDATE backups SET parent_id = ?, incremental = 1, checkpoint = ? WHERE id = ?", parent.id, manifest.checkpoint, id)
          return true
        end
        message = "this is a changes-only backup and #{problem}, so it can't be restored"
        Hotdish.db.writer.exec("UPDATE backups SET status = 'failed', error = ?, incremental = 1, checkpoint = NULL WHERE id = ?", message, id)
        Log.warn { "marked backup #{id} of #{row.vm_name} failed: #{message}" }
        false
      end

      private def chain_problem(row : Backup, manifest : Manifest) : String?
        return "its list of earlier backups doesn't add up" unless manifest.chain_ok?(row.object_prefix)
        parent_prefix = manifest.parent.not_nil!
        parent = BackupRepository.new.backup_for_prefix(parent_prefix) || return "the panel has no record of the backup it builds on"
        return "the backup it builds on belongs to another VM" unless parent.vm_id == row.vm_id && parent.host_id == row.host_id
        return "the backup it builds on is #{parent.status}" unless parent.succeeded?
        return "the backup it builds on has no checkpoint" unless parent.checkpoint && parent.checkpoint == manifest.parent_checkpoint
        return "a destination lacks its parent" unless (Copies.ids(row.id, "succeeded") - Copies.ids(parent.id, "succeeded")).empty?
        members = chain_of(parent) || return "an earlier backup in its chain no longer exists"
        return "its list of earlier backups differs from the panel's" unless members.size == manifest.chain.size
        members.zip(manifest.chain).each do |(member, link)|
          return "its list of earlier backups differs from the panel's" unless member.object_prefix == link.object_prefix && member.sha256 == link.sha256 && member.size_bytes == link.size_bytes
          known = begin
            Chain.piece(member).disks
          rescue Error
            return "an earlier backup in its chain has extra disks the panel can't read"
          end
          return "its list of earlier backups differs from the panel's" unless HostTypes::ChainDisk.same?(known, link.disks)
        end
        names = manifest.disks.map(&.name).sort
        return "its extra disks differ from the ones in the backups it builds on" unless manifest.chain.all? { |link| link.disks.map(&.name).sort == names }
        nil
      end
    end
  end
end
