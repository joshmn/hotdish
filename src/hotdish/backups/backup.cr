require "json"
require "./backups"

module Hotdish
  module Backups
    record Backup,
      id : Int64,
      host_id : Int64,
      vm_id : Int64?,
      vm_name : String,
      kind : String,
      object_prefix : String,
      status : String,
      size_bytes : Int64?,
      sha256 : String?,
      duration_ms : Int64?,
      manifest : String?,
      error : String?,
      job_id : Int64?,
      started_at : Int64,
      finished_at : Int64?,
      parent_id : Int64? = nil,
      incremental : Bool = false,
      checkpoint : String? = nil do
      include JSON::Serializable

      COPIES_SQL      = "MAX(1, (SELECT COUNT(*) FROM backup_copies WHERE backup_id = backups.id AND status = 'succeeded'))"
      TOTAL_BYTES_SQL = "#{COPIES_SQL} * (COALESCE(size_bytes, 0) + CASE WHEN json_valid(manifest) THEN COALESCE((SELECT SUM(json_extract(d.value, '$.size_bytes')) FROM json_each(manifest, '$.disks') d), 0) ELSE 0 END)"

      COLUMNS = "id, host_id, vm_id, vm_name, kind, object_prefix, status, size_bytes, sha256, duration_ms, manifest, error, job_id, started_at, finished_at, parent_id, incremental, checkpoint"

      def self.from_rs(rs : DB::ResultSet) : Backup
        new(rs.read(Int64), rs.read(Int64), rs.read(Int64?), rs.read(String), rs.read(String), rs.read(String), rs.read(String),
          rs.read(Int64?), rs.read(String?), rs.read(Int64?), rs.read(String?), rs.read(String?), rs.read(Int64?), rs.read(Int64), rs.read(Int64?),
          rs.read(Int64?), rs.read(Int64) != 0, rs.read(String?))
      end

      def succeeded? : Bool
        status == "succeeded"
      end

      def running? : Bool
        status == "running"
      end

      def restorable? : Bool
        succeeded? && kind != "database"
      end

      def full? : Bool
        !incremental
      end

      def total_bytes : Int64
        main = size_bytes || 0_i64
        raw = manifest
        return main unless raw
        disks = JSON.parse(raw)["disks"]?.try(&.as_a?)
        return main unless disks
        main + disks.sum(0_i64) { |disk| disk["size_bytes"]?.try(&.as_i64?) || 0_i64 }
      rescue JSON::ParseException
        size_bytes || 0_i64
      end

      def started_time : Time
        Time.unix(started_at)
      end
    end
  end
end
