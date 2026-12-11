require "../../backups/backup"

module Hotdish
  module Web
    module Presenters
      module BackupUsage
        DAY = 86_400_i64

        record Row, name : String, deleted : Bool, count : Int64, full : Int64, bytes : Int64, oldest : Int64, newest : Int64 do
          def changes : Int64
            count - full
          end
        end

        record Summary, rows : Array(Row), total : Int64, count : Int64, week : Int64, month : Int64, database : Int64, database_count : Int64 do
          def share(row : Row) : String
            return "-" if total <= 0
            percent = row.bytes * 100.0 / total
            percent < 1 && row.bytes > 0 ? "under 1%" : "#{percent.round.to_i}%"
          end
        end

        def self.build(now : Int64 = Time.utc.to_unix) : Summary
          total_sql = Backups::Backup::TOTAL_BYTES_SQL
          live = Hotdish.db.reader.query_all("SELECT id FROM vms", as: Int64).to_set
          rows = Hotdish.db.reader.query_all(
            "SELECT vm_id, vm_name, COUNT(*), SUM(CASE WHEN incremental = 0 THEN 1 ELSE 0 END), COALESCE(SUM(#{total_sql}), 0), MIN(started_at), MAX(started_at) " \
            "FROM backups WHERE kind != 'database' AND status = 'succeeded' GROUP BY COALESCE(vm_id, -1), vm_name",
            as: {Int64?, String, Int64, Int64, Int64, Int64, Int64}
          ).map do |(vm_id, name, count, full, bytes, oldest, newest)|
            Row.new(name, vm_id.nil? || !live.includes?(vm_id), count, full, bytes, oldest, newest)
          end
          rows.sort_by! { |row| {-row.bytes, row.name} }
          week, month = Hotdish.db.reader.query_one(
            "SELECT COALESCE(SUM(CASE WHEN started_at >= ? THEN #{total_sql} ELSE 0 END), 0), COALESCE(SUM(CASE WHEN started_at >= ? THEN #{total_sql} ELSE 0 END), 0) " \
            "FROM backups WHERE kind != 'database' AND status = 'succeeded'",
            now - 7 * DAY, now - 30 * DAY, as: {Int64, Int64}
          )
          database, database_count = Hotdish.db.reader.query_one(
            "SELECT COALESCE(SUM(#{total_sql}), 0), COUNT(*) FROM backups WHERE kind = 'database' AND status = 'succeeded'",
            as: {Int64, Int64}
          )
          Summary.new(rows, rows.sum(&.bytes), rows.sum(&.count), week, month, database, database_count)
        end
      end
    end
  end
end
