require "json"
require "./backups"

module Hotdish
  module Backups
    record Drill,
      id : Int64,
      vm_id : Int64?,
      backup_id : Int64?,
      status : String,
      error : String?,
      duration_ms : Int64?,
      job_id : Int64?,
      started_at : Int64,
      finished_at : Int64? do
      include JSON::Serializable

      COLUMNS = "id, vm_id, backup_id, status, error, duration_ms, job_id, started_at, finished_at"

      def self.from_rs(rs : DB::ResultSet) : Drill
        new(rs.read(Int64), rs.read(Int64?), rs.read(Int64?), rs.read(String), rs.read(String?), rs.read(Int64?), rs.read(Int64?), rs.read(Int64), rs.read(Int64?))
      end
    end
  end
end
