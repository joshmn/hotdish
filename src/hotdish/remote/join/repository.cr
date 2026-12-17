module Hotdish
  module Remote
    module Join
      class Repository
        def row_from(values) : Row
          id, digest, name, tailscale, bridge, agent, base, trusted, status, step, error, ip, arch, job, expires, created = values
          Row.new(id, digest, name, tailscale == 1, bridge == 1, agent, base, trusted == 1, status, step, error, ip, arch, job, expires, created)
        end

        def find(id : Int64) : Row?
          Hotdish.db.reader.query_one?("SELECT #{COLUMNS} FROM host_joins WHERE id = ?", id, as: TYPES).try { |values| row_from(values) }
        end

        def lookup(token : String) : Row?
          value = Token.new.digest(token) || return nil
          Hotdish.db.reader.query_one?("SELECT #{COLUMNS} FROM host_joins WHERE token_hash = ?", value, as: TYPES).try { |values| row_from(values) }
        end

        def consumed?(row : Row) : Bool
          !Hotdish.db.reader.query_one?("SELECT used_at FROM enrollment_tokens WHERE token_hash = ?", row.token_hash, as: Int64?).nil?
        end

        def usable?(row : Row, now : Int64 = Time.utc.to_unix) : Bool
          !row.expired?(now) && !row.failed? && !consumed?(row)
        end

        def pending(now : Int64 = Time.utc.to_unix) : Array(Row)
          sweep(now)
          Hotdish.db.reader.query_all("SELECT #{COLUMNS} FROM host_joins WHERE status != 'connected' AND (expires_at > ? OR status = 'running') ORDER BY created_at", now, as: TYPES).map { |values| row_from(values) }
        end

        def sweep(now : Int64 = Time.utc.to_unix) : Nil
          stale = now - STATUS_GRACE.total_seconds.to_i64
          Hotdish.db.writer.exec("DELETE FROM enrollment_tokens WHERE used_at IS NULL AND token_hash IN (SELECT token_hash FROM host_joins WHERE (expires_at <= ? AND status != 'running') OR expires_at <= ?)", now, stale)
          Hotdish.db.writer.exec("DELETE FROM host_joins WHERE (expires_at <= ? AND status != 'running') OR expires_at <= ?", now, stale)
        end

        def row_creator(id : Int64) : String
          Hotdish.db.reader.query_one?("SELECT created_by FROM host_joins WHERE id = ?", id, as: String) || "system"
        end

        def consumed_at(row : Row) : Int64?
          Hotdish.db.reader.query_one?("SELECT used_at FROM enrollment_tokens WHERE token_hash = ?", row.token_hash, as: Int64?)
        end
      end
    end
  end
end
