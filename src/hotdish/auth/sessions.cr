require "digest/sha256"
require "random/secure"
require "./errors"

module Hotdish
  module Auth
    module Sessions
      Log = ::Log.for("auth")

      IDLE_TIMEOUT      = 12.hours
      ABSOLUTE_LIFETIME = 7.days
      REMEMBER_LIFETIME = 30.days
      TOUCH_INTERVAL    = 60

      record Session,
        id : Int64,
        user_id : Int64,
        username : String,
        csrf_token : String,
        totp_verified : Bool,
        remember : Bool,
        source_ip : String?,
        user_agent : String?,
        created_at : Int64,
        last_seen_at : Int64,
        expires_at : Int64,
        external_provider : String? = nil,
        external_identity : String? = nil,
        external_binding : String? = nil

      def self.hash_token(token : String) : String
        Digest::SHA256.hexdigest(token)
      end

      def self.new_token : String
        Random::Secure.urlsafe_base64(32, padding: false)
      end

      def self.lifetime(remember : Bool) : Time::Span
        remember ? REMEMBER_LIFETIME : ABSOLUTE_LIFETIME
      end

      def self.idle_timeout(remember : Bool) : Time::Span
        remember ? REMEMBER_LIFETIME : IDLE_TIMEOUT
      end

      def self.create(user_id : Int64, source_ip : String? = nil, user_agent : String? = nil, totp_verified : Bool = false, remember : Bool = false, now : Time = Time.utc, external_provider : String? = nil, external_identity : String? = nil, external_binding : String? = nil) : {String, Int64}
        token = new_token
        stamp = now.to_unix
        expires = stamp + lifetime(remember).total_seconds.to_i64
        id = Hotdish.db.writer.exec(<<-SQL, hash_token(token), user_id, new_token, totp_verified ? 1 : 0, remember ? 1 : 0, source_ip, user_agent.try(&.[0, 255]), stamp, stamp, expires, external_provider, external_identity, external_binding).last_insert_id
          INSERT INTO sessions (token_hash, user_id, csrf_token, totp_verified, remember, source_ip, user_agent, created_at, last_seen_at, expires_at, external_provider, external_identity, external_binding)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
          SQL
        {token, id}
      end

      def self.expires_at(session_id : Int64) : Time?
        Hotdish.db.reader.query_one?("SELECT expires_at FROM sessions WHERE id = ?", session_id, as: Int64).try { |stamp| Time.unix(stamp) }
      end

      @@on_revoke : Proc(Int64, Nil)? = nil

      def self.on_revoke=(callback : Proc(Int64, Nil)?) : Nil
        @@on_revoke = callback
      end

      def self.find(token : String, now : Time = Time.utc) : Session?
        digest = hash_token(token)
        session = Hotdish.db.reader.query_one?(<<-SQL, digest) { |row| read(row) }
          SELECT s.id, s.user_id, u.username, s.csrf_token, s.totp_verified, s.remember, s.source_ip, s.user_agent, s.created_at, s.last_seen_at, s.expires_at, s.external_provider, s.external_identity, s.external_binding
          FROM sessions s JOIN users u ON u.id = s.user_id
          WHERE s.token_hash = ?
          SQL
        return unless session
        unless ExternalLogin.session_allowed?(session.external_provider, session.external_identity, session.external_binding, session.username)
          destroy_by_id(session.id)
          return
        end
        stamp = now.to_unix
        if session.expires_at <= stamp || session.last_seen_at + idle_timeout(session.remember).total_seconds.to_i64 <= stamp
          destroy_by_id(session.id)
          return
        end
        if stamp - session.last_seen_at >= TOUCH_INTERVAL
          Hotdish.db.writer.exec("UPDATE sessions SET last_seen_at = ? WHERE id = ?", stamp, session.id)
        end
        session
      end

      def self.rotate(session_id : Int64, verified : Bool = false) : String
        token = new_token
        if verified
          Hotdish.db.writer.exec("UPDATE sessions SET token_hash = ?, csrf_token = ?, totp_verified = 1 WHERE id = ?", hash_token(token), new_token, session_id)
        else
          Hotdish.db.writer.exec("UPDATE sessions SET token_hash = ?, csrf_token = ? WHERE id = ?", hash_token(token), new_token, session_id)
        end
        token
      end

      def self.verify_totp(session_id : Int64) : String
        rotate(session_id, true)
      end

      def self.set_pending_totp(session_id : Int64, secret : String) : Nil
        Hotdish.db.writer.exec("UPDATE sessions SET pending_totp_secret = ? WHERE id = ?", Hotdish.secret_box.encrypt(secret), session_id)
      end

      def self.pending_totp(session_id : Int64) : String?
        stored = Hotdish.db.reader.query_one?("SELECT pending_totp_secret FROM sessions WHERE id = ?", session_id, as: String?)
        stored.try { |value| Hotdish.secret_box.decrypt(value) }
      end

      def self.destroy(token : String) : Nil
        id = Hotdish.db.reader.query_one?("SELECT id FROM sessions WHERE token_hash = ?", hash_token(token), as: Int64)
        destroy_by_id(id) if id
      end

      def self.destroy_by_id(id : Int64) : Nil
        Hotdish.db.writer.exec("DELETE FROM sessions WHERE id = ?", id)
        revoked([id])
      end

      def self.destroy_for_user(user_id : Int64, except : Int64? = nil) : Nil
        ids = Hotdish.db.reader.query_all("SELECT id FROM sessions WHERE user_id = ? AND id != ?", user_id, except || 0_i64, as: Int64)
        Hotdish.db.writer.exec("DELETE FROM sessions WHERE user_id = ? AND id != ?", user_id, except || 0_i64)
        revoked(ids)
      end

      def self.purge_expired(now : Time = Time.utc) : Nil
        stamp = now.to_unix
        idle = stamp - IDLE_TIMEOUT.total_seconds.to_i64
        remembered_idle = stamp - REMEMBER_LIFETIME.total_seconds.to_i64
        ids = Hotdish.db.reader.query_all("SELECT id FROM sessions WHERE expires_at <= ? OR last_seen_at <= CASE remember WHEN 1 THEN ? ELSE ? END", stamp, remembered_idle, idle, as: Int64)
        Hotdish.db.writer.exec("DELETE FROM sessions WHERE expires_at <= ? OR last_seen_at <= CASE remember WHEN 1 THEN ? ELSE ? END", stamp, remembered_idle, idle)
        revoked(ids)
      end

      private def self.revoked(ids : Array(Int64)) : Nil
        callback = @@on_revoke
        return unless callback
        ids.each do |id|
          callback.call(id)
        rescue error
          Log.warn(exception: error) { "session revoke hook failed" }
        end
      end

      def self.count_for(user_id : Int64) : Int64
        Hotdish.db.reader.query_one("SELECT COUNT(*) FROM sessions WHERE user_id = ?", user_id, as: Int64)
      end

      def self.revoke_disallowed_external : Nil
        rows = Hotdish.db.reader.query_all(<<-SQL, as: {Int64, String, String?, String?, String?})
          SELECT s.id, u.username, s.external_provider, s.external_identity, s.external_binding
          FROM sessions s JOIN users u ON u.id = s.user_id WHERE s.external_provider IS NOT NULL
          SQL
        rows.each do |(id, username, provider, identity, binding)|
          destroy_by_id(id) unless ExternalLogin.session_allowed?(provider, identity, binding, username)
        end
      end

      private def self.read(rs : DB::ResultSet) : Session
        Session.new(rs.read(Int64), rs.read(Int64), rs.read(String), rs.read(String), rs.read(Int64) == 1, rs.read(Int64) == 1, rs.read(String?), rs.read(String?), rs.read(Int64), rs.read(Int64), rs.read(Int64), rs.read(String?), rs.read(String?), rs.read(String?))
      end
    end
  end
end
