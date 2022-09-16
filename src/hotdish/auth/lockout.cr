module Hotdish
  module Auth
    module Lockout
      WINDOW       = 10.minutes
      MAX_FAILURES = 5
      RETENTION    = 1.day

      def self.key(username : String) : String
        username.strip.downcase[0, 128]
      end

      def self.failures(username : String, now : Time = Time.utc) : Int64
        since = now.to_unix - WINDOW.total_seconds.to_i64
        Hotdish.db.reader.query_one("SELECT COUNT(*) FROM login_attempts WHERE username = ? AND success = 0 AND created_at > ?", key(username), since, as: Int64)
      end

      def self.locked?(username : String, now : Time = Time.utc) : Bool
        failures(username, now) >= MAX_FAILURES
      end

      def self.first_refusal?(username : String, now : Time = Time.utc) : Bool
        failures(username, now) == MAX_FAILURES
      end

      def self.record(username : String, success : Bool, source_ip : String? = nil, now : Time = Time.utc) : Nil
        Hotdish.db.writer.exec("INSERT INTO login_attempts (username, source_ip, success, created_at) VALUES (?, ?, ?, ?)", key(username), source_ip, success ? 1 : 0, now.to_unix)
        purge(now) if rand(50) == 0
      end

      def self.purge(now : Time = Time.utc) : Nil
        Hotdish.db.writer.exec("DELETE FROM login_attempts WHERE created_at < ?", now.to_unix - RETENTION.total_seconds.to_i64)
      end
    end
  end
end
