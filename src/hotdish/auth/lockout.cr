module Hotdish
  module Auth
    module Lockout
      WINDOW       = 10.minutes
      MAX_FAILURES =  5
      GLOBAL_MAX   = 50
      SOURCE_MAX   = 20
      RETENTION    = 1.day

      enum Failure
        First
        Locked
        Repeat
      end

      def self.key(username : String) : String
        username.strip.downcase[0, 128]
      end

      def self.failures(username : String, now : Time = Time.utc) : Int64
        since = now.to_unix - WINDOW.total_seconds.to_i64
        Hotdish.db.reader.query_one("SELECT COUNT(*) FROM login_attempts WHERE username = ? AND success = 0 AND created_at > ?", key(username), since, as: Int64)
      end

      def self.failures(username : String, source_ip : String?, now : Time = Time.utc) : Int64
        since = now.to_unix - WINDOW.total_seconds.to_i64
        Hotdish.db.reader.query_one("SELECT COUNT(*) FROM login_attempts WHERE username = ? AND COALESCE(source_ip, '') = ? AND success = 0 AND created_at > ?", key(username), source_ip || "", since, as: Int64)
      end

      def self.source_failures(source_ip : String?, now : Time = Time.utc) : Int64
        return 0_i64 if source_ip.nil? || source_ip.empty?
        since = now.to_unix - WINDOW.total_seconds.to_i64
        Hotdish.db.reader.query_one("SELECT COUNT(*) FROM login_attempts WHERE source_ip = ? AND success = 0 AND created_at > ?", source_ip, since, as: Int64)
      end

      def self.source_locked?(source_ip : String?, now : Time = Time.utc) : Bool
        source_failures(source_ip, now) >= SOURCE_MAX
      end

      def self.locked?(username : String, source_ip : String? = nil, now : Time = Time.utc) : Bool
        failures(username, source_ip, now) >= MAX_FAILURES || failures(username, now) >= GLOBAL_MAX
      end

      def self.record(username : String, success : Bool, source_ip : String? = nil, now : Time = Time.utc) : Nil
        Hotdish.db.writer.exec("INSERT INTO login_attempts (username, source_ip, success, created_at) VALUES (?, ?, ?, ?)", key(username), source_ip, success ? 1 : 0, now.to_unix)
        purge(now) if rand(50) == 0
      end

      def self.record_failure(username : String, source_ip : String? = nil, now : Time = Time.utc) : Failure
        before = failures(username, now)
        record(username, false, source_ip, now)
        return Failure::Locked if failures(username, source_ip, now) == MAX_FAILURES || before + 1 == GLOBAL_MAX
        before == 0 ? Failure::First : Failure::Repeat
      end

      def self.clear(username : String) : Nil
        Hotdish.db.writer.exec("DELETE FROM login_attempts WHERE username = ? AND success = 0", key(username))
      end

      def self.purge(now : Time = Time.utc) : Nil
        Hotdish.db.writer.exec("DELETE FROM login_attempts WHERE created_at < ?", now.to_unix - RETENTION.total_seconds.to_i64)
      end
    end
  end
end
