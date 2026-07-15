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

      def started_time : Time
        Time.unix(started_at)
      end
    end
  end
end
