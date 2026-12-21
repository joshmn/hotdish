require "../../backups/db_backup"

module Hotdish
  module Web
    module Presenters
      record DatabaseStats, size : Int64, reusable : Int64, wal : Int64, version : String, backed_up_at : Int64? do
        def self.read : self
          reader = Hotdish.db.reader
          page_size = reader.query_one("PRAGMA page_size", as: Int64)
          pages = reader.query_one("PRAGMA page_count", as: Int64)
          free_pages = reader.query_one("PRAGMA freelist_count", as: Int64)
          version = reader.query_one("SELECT sqlite_version()", as: String)
          wal = File.info?("#{Hotdish.db.path}-wal").try(&.size) || 0_i64
          new(pages * page_size, free_pages * page_size, wal, version, last_backup)
        end

        private def self.last_backup : Int64?
          return Backups::DbBackup.local_snapshot_after(0_i64) if Backups::Destinations.selected.empty?
          Hotdish.db.reader.query_one("SELECT MAX(started_at) FROM backups WHERE kind = 'database' AND status = 'succeeded'", as: Int64?)
        end
      end
    end
  end
end
