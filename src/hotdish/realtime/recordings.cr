require "../paths"
require "../database"
require "../settings"
require "../runtime"
require "./realtime"

module Hotdish
  module Realtime
    module Recordings
      @@pruning = false

      COLUMNS = "id, vm_name, actor, mode, recording_path, started_at, ended_at, host_id"

      record Row, id : Int64, vm_name : String, actor : String, mode : String, recording_path : String?, started_at : Int64, ended_at : Int64?, host_id : Int64? = nil do
        def host? : Bool
          mode == "host"
        end
      end

      def self.path_for(id : Int64) : String
        File.join(Paths.recordings, "#{id}.cast")
      end

      def self.begin_session(vm_name : String, actor : String, mode : String, record : Bool, host_id : Int64? = nil) : Row
        id = Hotdish.db.writer.exec("INSERT INTO terminal_sessions (vm_name, actor, mode, host_id) VALUES (?, ?, ?, ?)", vm_name, actor, mode, host_id).last_insert_id
        if record
          Dir.mkdir_p(Paths.recordings)
          Hotdish.db.writer.exec("UPDATE terminal_sessions SET recording_path = ? WHERE id = ?", path_for(id), id)
        end
        find!(id)
      end

      def self.set_mode(id : Int64, mode : String) : Nil
        Hotdish.db.writer.exec("UPDATE terminal_sessions SET mode = ? WHERE id = ?", mode, id)
      end

      def self.finish(id : Int64) : Nil
        Hotdish.db.writer.exec("UPDATE terminal_sessions SET ended_at = unixepoch() WHERE id = ? AND ended_at IS NULL", id)
      end

      def self.find(id : Int64) : Row?
        Hotdish.db.reader.query_one?("SELECT #{COLUMNS} FROM terminal_sessions WHERE id = ?", id) do |rs|
          read_row(rs)
        end
      end

      def self.find!(id : Int64) : Row
        find(id) || raise Error.new("no terminal session #{id}")
      end

      def self.for_vm(vm_name : String, limit : Int32 = 50) : Array(Row)
        rows = [] of Row
        Hotdish.db.reader.query_each("SELECT #{COLUMNS} FROM terminal_sessions WHERE vm_name = ? AND mode <> 'host' ORDER BY id DESC LIMIT ?", vm_name, limit) do |rs|
          rows << read_row(rs)
        end
        rows
      end

      def self.for_host(host_id : Int64, limit : Int32 = 20) : Array(Row)
        rows = [] of Row
        Hotdish.db.reader.query_each("SELECT #{COLUMNS} FROM terminal_sessions WHERE host_id = ? AND mode = 'host' ORDER BY id DESC LIMIT ?", host_id, limit) do |rs|
          rows << read_row(rs)
        end
        rows
      end

      def self.cast_file(id : Int64) : String?
        row = find(id)
        return unless row && row.recording_path
        path = path_for(id)
        File.file?(path) ? path : nil
      end

      def self.prune(now : Time = Time.utc, days : Int32 = Settings.int("terminal.recording_retention_days")) : Int32
        return 0 if days <= 0
        cutoff = (now - days.days).to_unix
        removed = 0
        stale = [] of Int64
        Hotdish.db.reader.query_each("SELECT id FROM terminal_sessions WHERE recording_path IS NOT NULL AND started_at < ?", cutoff) do |rs|
          stale << rs.read(Int64)
        end
        stale.each do |id|
          path = path_for(id)
          if File.file?(path)
            File.delete(path)
            removed += 1
          end
          Hotdish.db.writer.exec("UPDATE terminal_sessions SET recording_path = NULL WHERE id = ?", id)
        end
        if Dir.exists?(Paths.recordings)
          Dir.each_child(Paths.recordings) do |name|
            next unless name.ends_with?(".cast")
            path = File.join(Paths.recordings, name)
            next unless File.file?(path) && File.info(path).modification_time.to_unix < cutoff
            File.delete(path)
            removed += 1
          end
        end
        removed
      end

      def self.max_bytes : Int64?
        megabytes = Settings.get("terminal.recording_max_mb", "256").to_i64? || 256_i64
        megabytes > 0 ? megabytes * 1024 * 1024 : nil
      end

      def self.player_limit : Int64
        max_bytes || 256_i64 * 1024 * 1024
      end

      def self.close_orphans : Int32
        Hotdish.db.writer.exec("UPDATE terminal_sessions SET ended_at = unixepoch() WHERE ended_at IS NULL").rows_affected.to_i32
      end

      def self.start_pruning : Nil
        return if @@pruning
        @@pruning = true
        Runtime.every(24.hours, "recordings-prune") do
          removed = prune
          Log.info { "deleted #{removed} old terminal recordings" } if removed > 0
        end
      end

      private def self.read_row(rs : DB::ResultSet) : Row
        Row.new(rs.read(Int64), rs.read(String), rs.read(String), rs.read(String), rs.read(String?), rs.read(Int64), rs.read(Int64?), rs.read(Int64?))
      end
    end
  end
end
