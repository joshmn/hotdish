require "digest/sha256"
require "random/secure"
require "./errors"

module Hotdish
  module Auth
    module Sessions
      IDLE_TIMEOUT      = 12.hours
      ABSOLUTE_LIFETIME = 7.days
      TOUCH_INTERVAL    = 60

      record Session,
        id : Int64,
        user_id : Int64,
        username : String,
        csrf_token : String,
        totp_verified : Bool,
        source_ip : String?,
        user_agent : String?,
        created_at : Int64,
        last_seen_at : Int64,
        expires_at : Int64

      def self.hash_token(token : String) : String
        Digest::SHA256.hexdigest(token)
      end

      def self.new_token : String
        Random::Secure.urlsafe_base64(32, padding: false)
      end

      def self.create(user_id : Int64, source_ip : String? = nil, user_agent : String? = nil, totp_verified : Bool = false, now : Time = Time.utc) : {String, Int64}
        token = new_token
        stamp = now.to_unix
        id = Hotdish.db.writer.exec(<<-SQL, hash_token(token), user_id, new_token, totp_verified ? 1 : 0, source_ip, user_agent.try(&.[0, 255]), stamp, stamp, stamp + ABSOLUTE_LIFETIME.total_seconds.to_i64).last_insert_id
          INSERT INTO sessions (token_hash, user_id, csrf_token, totp_verified, source_ip, user_agent, created_at, last_seen_at, expires_at)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
          SQL
        {token, id}
      end

      def self.find(token : String, now : Time = Time.utc) : Session?
        digest = hash_token(token)
        session = Hotdish.db.reader.query_one?(<<-SQL, digest) { |row| read(row) }
          SELECT s.id, s.user_id, u.username, s.csrf_token, s.totp_verified, s.source_ip, s.user_agent, s.created_at, s.last_seen_at, s.expires_at
          FROM sessions s JOIN users u ON u.id = s.user_id
          WHERE s.token_hash = ?
          SQL
        return unless session
        stamp = now.to_unix
        if session.expires_at <= stamp || session.last_seen_at + IDLE_TIMEOUT.total_seconds.to_i64 <= stamp
          destroy_by_id(session.id)
          return
        end
        if stamp - session.last_seen_at >= TOUCH_INTERVAL
          Hotdish.db.writer.exec("UPDATE sessions SET last_seen_at = ? WHERE id = ?", stamp, session.id)
        end
        session
      end

      def self.verify_totp(session_id : Int64) : String
        token = new_token
        Hotdish.db.writer.exec("UPDATE sessions SET token_hash = ?, csrf_token = ?, totp_verified = 1 WHERE id = ?", hash_token(token), new_token, session_id)
        token
      end

      def self.destroy(token : String) : Nil
        Hotdish.db.writer.exec("DELETE FROM sessions WHERE token_hash = ?", hash_token(token))
      end

      def self.destroy_by_id(id : Int64) : Nil
        Hotdish.db.writer.exec("DELETE FROM sessions WHERE id = ?", id)
      end

      def self.destroy_for_user(user_id : Int64, except : Int64? = nil) : Nil
        if except
          Hotdish.db.writer.exec("DELETE FROM sessions WHERE user_id = ? AND id != ?", user_id, except)
        else
          Hotdish.db.writer.exec("DELETE FROM sessions WHERE user_id = ?", user_id)
        end
      end

      def self.purge_expired(now : Time = Time.utc) : Nil
        stamp = now.to_unix
        Hotdish.db.writer.exec("DELETE FROM sessions WHERE expires_at <= ? OR last_seen_at <= ?", stamp, stamp - IDLE_TIMEOUT.total_seconds.to_i64)
      end

      def self.count_for(user_id : Int64) : Int64
        Hotdish.db.reader.query_one("SELECT COUNT(*) FROM sessions WHERE user_id = ?", user_id, as: Int64)
      end

      private def self.read(rs : DB::ResultSet) : Session
        Session.new(rs.read(Int64), rs.read(Int64), rs.read(String), rs.read(String), rs.read(Int64) == 1, rs.read(String?), rs.read(String?), rs.read(Int64), rs.read(Int64), rs.read(Int64))
      end
    end
  end
end
