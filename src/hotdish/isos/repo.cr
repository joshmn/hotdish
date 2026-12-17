module Hotdish
  module Isos
    module Repo
      def self.for_host(host_id : Int64) : Array(Iso)
        Hotdish.db.reader.query_all("SELECT #{Iso::COLUMNS} FROM isos WHERE host_id = ? ORDER BY name", host_id) { |rs| Iso.from_rs(rs) }
      end

      def self.ready_for_host(host_id : Int64) : Array(Iso)
        for_host(host_id).select(&.ready?)
      end

      def self.all_ready : Array(Iso)
        Hotdish.db.reader.query_all("SELECT #{Iso::COLUMNS} FROM isos WHERE status = 'ready' ORDER BY host_id, name") { |rs| Iso.from_rs(rs) }
      end

      def self.find?(id : Int64) : Iso?
        Hotdish.db.reader.query_one?("SELECT #{Iso::COLUMNS} FROM isos WHERE id = ?", id) { |rs| Iso.from_rs(rs) }
      end

      def self.find!(id : Int64) : Iso
        find?(id) || raise VMs::NotFoundError.new("that ISO doesn't exist")
      end

      def self.find_by_name?(host_id : Int64, name : String) : Iso?
        Hotdish.db.reader.query_one?("SELECT #{Iso::COLUMNS} FROM isos WHERE host_id = ? AND name = ?", host_id, name) { |rs| Iso.from_rs(rs) }
      end

      def self.users(iso_id : Int64) : Array(String)
        Hotdish.db.reader.query_all(<<-SQL, iso_id, iso_id, as: String)
          SELECT v.name FROM vm_iso_installs i JOIN vms v ON v.id = i.vm_id
          WHERE i.ejected_at IS NULL AND (i.iso_id = ? OR i.drivers_iso_id = ?) ORDER BY v.name
          SQL
      end

      def self.users_for(ids : Array(Int64)) : Hash(Int64, Array(String))
        found = {} of Int64 => Array(String)
        return found if ids.empty?
        marks = Array.new(ids.size, "?").join(", ")
        args = ids + ids
        Hotdish.db.reader.query_each(<<-SQL, args: args.map(&.as(DB::Any))) do |rs|
          SELECT i.iso_id, i.drivers_iso_id, v.name FROM vm_iso_installs i JOIN vms v ON v.id = i.vm_id
          WHERE i.ejected_at IS NULL AND (i.iso_id IN (#{marks}) OR i.drivers_iso_id IN (#{marks})) ORDER BY v.name
          SQL
          iso_id = rs.read(Int64?)
          drivers_id = rs.read(Int64?)
          name = rs.read(String)
          (found[iso_id] ||= [] of String) << name if iso_id && ids.includes?(iso_id)
          (found[drivers_id] ||= [] of String) << name if drivers_id && drivers_id != iso_id && ids.includes?(drivers_id)
        end
        found
      end

      def self.set_ready(id : Int64, size : Int64, sha256 : String) : Nil
        Hotdish.db.writer.exec("UPDATE isos SET status = 'ready', size_bytes = ?, sha256 = ?, error = NULL, upload_id = NULL, updated_at = unixepoch() WHERE id = ?", size, sha256, id)
      end

      def self.set_failed(id : Int64, error : String) : Nil
        Hotdish.db.writer.exec("UPDATE isos SET status = 'failed', error = ?, updated_at = unixepoch() WHERE id = ?", error, id)
      end

      def self.delete(id : Int64) : Nil
        Hotdish.db.writer.exec("DELETE FROM isos WHERE id = ?", id)
      end

      def self.settle_stale(host_id : Int64) : Nil
        Hotdish.db.writer.exec(<<-SQL, host_id)
          UPDATE isos SET status = 'failed', error = 'the download stopped before it finished', updated_at = unixepoch()
          WHERE host_id = ? AND status = 'downloading'
            AND (job_id IS NULL OR job_id IN (SELECT id FROM jobs WHERE status NOT IN ('queued', 'waiting', 'running')))
          SQL
      end

      def self.attach_job(id : Int64, job_id : Int64) : Nil
        Hotdish.db.writer.exec("UPDATE isos SET job_id = ? WHERE id = ?", job_id, id)
      end

      def self.rediscovered(id : Int64, size : Int64) : Nil
        Hotdish.db.writer.exec("UPDATE isos SET status = 'ready', error = NULL, size_bytes = ?, updated_at = unixepoch() WHERE id = ?", size, id)
      end

      def self.found(host_id : Int64, name : String, size : Int64) : Nil
        Hotdish.db.writer.exec(<<-SQL, host_id, name, size)
          INSERT OR IGNORE INTO isos (host_id, name, size_bytes, source, status, created_by) VALUES (?, ?, ?, 'found', 'ready', 'found in the folder')
          SQL
      end

      def self.arriving(host_id : Int64) : Array(String)
        Hotdish.db.reader.query_all("SELECT name FROM isos WHERE host_id = ? AND status IN ('uploading', 'downloading') ORDER BY name", host_id, as: String)
      end

      def self.mounted(host_id : Int64) : Array(String)
        Hotdish.db.reader.query_all(<<-SQL, host_id, as: String)
          SELECT v.name FROM vm_iso_installs i JOIN vms v ON v.id = i.vm_id
          WHERE v.host_id = ? AND i.ejected_at IS NULL ORDER BY v.name
          SQL
      end

      def self.insert(host_id : Int64, name : String, actor : Audit::Actor, *, source : String, status : String, url : String? = nil, sha256 : String? = nil, upload_id : String? = nil, size : Int64? = nil) : Int64
        Hotdish.db.writer.exec(<<-SQL, host_id, name, source, url, status, sha256, upload_id, size, actor.name).last_insert_id
          INSERT INTO isos (host_id, name, source, source_url, status, sha256, upload_id, size_bytes, created_by) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
          SQL

      rescue error : SQLite3::Exception
        raise Error.new("there's already an ISO called #{name} on that host") if error.message.to_s.includes?("UNIQUE")
        raise error
      end
    end
  end
end
