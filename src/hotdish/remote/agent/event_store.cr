require "../remote"
require "../protocol"

module Hotdish
  module Remote
    module Agent
      class EventStore
        RETENTION = {
          "job"       => 30 * 86400,
          "alert"     => 30 * 86400,
          "audit"     => 30 * 86400,
          "recording" => 30 * 86400,
          "metric"    => 7 * 86400,
        }

        record Row, seq : Int64, kind : String, payload : String do
          def event : Protocol::Event
            Protocol::Event.new(seq, kind, JSON.parse(payload), "ev-#{seq}")
          end
        end

        def initialize(@db : Database)
        end

        def insert(kind : String, payload : String, now : Int64 = Remote.now) : Int64
          @db.writer.exec("INSERT INTO events (kind, payload, created_at) VALUES (?, ?, ?)", kind, payload, now).last_insert_id
        end

        def acknowledge(seq : Int64) : Nil
          @db.writer.exec("DELETE FROM events WHERE seq = ?", seq)
          @db.writer.exec(<<-SQL, seq.to_s)
            INSERT INTO state (key, value, updated_at) VALUES ('last_acked_seq', ?, unixepoch())
            ON CONFLICT (key) DO UPDATE SET value = MAX(CAST(value AS INTEGER), CAST(excluded.value AS INTEGER)), updated_at = excluded.updated_at
            SQL
        end

        def epoch : String
          State.get(@db, "epoch") || begin
            value = Random::Secure.hex(8)
            State.set(@db, "epoch", value)
            value
          end
        end

        def last_acked_seq : Int64
          @db.reader.query_one?("SELECT value FROM state WHERE key = 'last_acked_seq'", as: String).try(&.to_i64?) || 0_i64
        end

        def pending_count : Int64
          @db.reader.query_one("SELECT COUNT(*) FROM events", as: Int64)
        end

        def max_seq : Int64
          @db.reader.query_one("SELECT COALESCE(MAX(seq), 0) FROM events", as: Int64)
        end

        def important(after : Int64, up_to : Int64, limit : Int32) : Array(Row)
          rows("SELECT seq, kind, payload FROM events WHERE kind != 'metric' AND seq > ? AND seq <= ? ORDER BY seq LIMIT ?", after, up_to, limit)
        end

        def metrics(after : Int64, up_to : Int64, limit : Int32) : Array(Row)
          rows("SELECT seq, kind, payload FROM events WHERE kind = 'metric' AND seq > ? AND seq <= ? ORDER BY seq LIMIT ?", after, up_to, limit)
        end

        def newer(after : Int64, limit : Int32) : Array(Row)
          rows("SELECT seq, kind, payload FROM events WHERE seq > ? ORDER BY seq LIMIT ?", after, limit)
        end

        def purge(now : Int64 = Remote.now) : Int32
          removed = 0
          RETENTION.each do |kind, seconds|
            removed += @db.writer.exec("DELETE FROM events WHERE kind = ? AND created_at < ?", kind, now - seconds).rows_affected.to_i32
          end
          removed
        end

        private def rows(sql : String, *args) : Array(Row)
          @db.reader.query_all(sql, *args) { |rs| Row.new(rs.read(Int64), rs.read(String), rs.read(String)) }
        end
      end

      class CommandStore
        TTL       = 24 * 3600
        RESTARTED = Protocol::AGENT_RESTARTED

        SECRET_PREFIX  = "enc1:"
        SECRET_METHODS = Protocol::COMMANDS.values.select(&.secret).map(&.name).to_set

        def initialize(@db : Database, @box : SecretBox? = nil)
        end

        def self.secret?(method : String) : Bool
          SECRET_METHODS.includes?(method)
        end

        def claim(id : String, now : Int64 = Remote.now) : Symbol
          inserted = @db.writer.exec("INSERT OR IGNORE INTO command_ids (id, response, created_at) VALUES (?, NULL, ?)", id, now).rows_affected
          return :new if inserted == 1
          raw(id) ? :done : :pending
        end

        def stored(id : String) : String?
          raw = @db.reader.query_one?("SELECT response FROM command_ids WHERE id = ?", id, as: String?)
          return raw unless raw && raw.starts_with?(SECRET_PREFIX)
          box = @box || return nil
          box.decrypt(raw.lchop(SECRET_PREFIX))
        rescue SecretBox::Error
          nil
        end

        def raw(id : String) : String?
          @db.reader.query_one?("SELECT response FROM command_ids WHERE id = ?", id, as: String?)
        end

        def finish(id : String, response : String, secret : Bool = false) : Nil
          value = secret && (box = @box) ? "#{SECRET_PREFIX}#{box.encrypt(response)}" : response
          @db.writer.exec("UPDATE command_ids SET response = ? WHERE id = ?", value, id)
        end

        def interrupt_pending : Int32
          rows = @db.reader.query_all("SELECT id FROM command_ids WHERE response IS NULL", as: String)
          rows.each do |id|
            finish(id, Protocol::ErrorFrame.new(RESTARTED, "the agent restarted while this command was running", id).to_json)
          end
          rows.size
        end

        def state(id : String) : Protocol::CallState
          found = @db.reader.query_one?("SELECT response FROM command_ids WHERE id = ?", id, as: String?)
          exists = !found.nil? || @db.reader.query_one?("SELECT 1 FROM command_ids WHERE id = ?", id, as: Int32) == 1
          return Protocol::CallState.new("unknown") unless exists
          return Protocol::CallState.new("running") unless found
          response = stored(id)
          return Protocol::CallState.new("unknown") unless response
          Protocol::CallState.new("done", response)
        end

        def purge(now : Int64 = Remote.now) : Int32
          @db.writer.exec("DELETE FROM command_ids WHERE created_at < ? AND response IS NOT NULL", now - TTL).rows_affected.to_i32
        end
      end

      class ConfigStore
        KEY = "config"

        @cached : AgentConfig? = nil

        def initialize(@db : Database, @box : SecretBox)
        end

        def save(config : AgentConfig) : Nil
          @db.writer.exec(<<-SQL, @box.encrypt(config.to_json))
            INSERT INTO state (key, value, updated_at) VALUES ('config', ?, unixepoch())
            ON CONFLICT (key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at
            SQL
          @cached = config
        end

        def load : AgentConfig?
          @cached ||= begin
            stored = @db.reader.query_one?("SELECT value FROM state WHERE key = 'config'", as: String)
            stored.try { |value| AgentConfig.from_json(@box.decrypt(value)) }
          rescue SecretBox::Error | JSON::ParseException | JSON::SerializableError
            nil
          end
        end
      end

      module State
        def self.get(db : Database, key : String) : String?
          db.reader.query_one?("SELECT value FROM state WHERE key = ?", key, as: String)
        end

        def self.get_int(db : Database, key : String) : Int64?
          get(db, key).try(&.to_i64?)
        end

        def self.set(db : Database, key : String, value : String) : Nil
          db.writer.exec(<<-SQL, key, value)
            INSERT INTO state (key, value, updated_at) VALUES (?, ?, unixepoch())
            ON CONFLICT (key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at
            SQL
        end

        def self.delete(db : Database, key : String) : Nil
          db.writer.exec("DELETE FROM state WHERE key = ?", key)
        end
      end
    end
  end
end
