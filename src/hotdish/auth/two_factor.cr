require "./sessions"
require "./errors"
require "./totp"
require "./users"

module Hotdish
  module Auth
    module TwoFactor
      def self.enabled?(user_id : Int64) : Bool
        Hotdish.db.reader.query_one?("SELECT totp_enabled FROM users WHERE id = ?", user_id, as: Int64) == 1
      end

      def self.begin_setup(user_id : Int64, session_id : Int64) : String
        raise Error.new("two factor is already enabled") if enabled?(user_id)
        existing = Sessions.pending_totp(session_id)
        return existing if existing
        secret = TOTP.generate_secret
        Sessions.set_pending_totp(session_id, secret)
        secret
      end

      def self.pending_secret(user_id : Int64, session_id : Int64) : String?
        enabled?(user_id) ? nil : Sessions.pending_totp(session_id)
      end

      def self.confirm_setup(user_id : Int64, session_id : Int64, code : String, now : Time = Time.utc) : Bool
        return false if enabled?(user_id)
        secret = Sessions.pending_totp(session_id)
        return false unless secret
        step = TOTP.verify(secret, code, now)
        return false unless step
        Hotdish.db.transaction do |conn|
          result = conn.exec("UPDATE users SET totp_secret = ?, totp_enabled = 1, totp_last_step = ?, updated_at = CAST(strftime('%s', 'now') AS INTEGER) WHERE id = ? AND totp_enabled = 0", Hotdish.secret_box.encrypt(secret), step, user_id)
          if result.rows_affected == 1
            conn.exec("UPDATE sessions SET pending_totp_secret = NULL WHERE user_id = ?", user_id)
            true
          else
            false
          end
        end
      end

      def self.verify(user_id : Int64, code : String, now : Time = Time.utc) : Bool
        return false unless enabled?(user_id)
        !consume(user_id, code, now).nil?
      end

      def self.reset(user_id : Int64) : Nil
        Hotdish.db.transaction do |conn|
          conn.exec("UPDATE users SET totp_secret = NULL, totp_enabled = 0, totp_last_step = 0, updated_at = CAST(strftime('%s', 'now') AS INTEGER) WHERE id = ?", user_id)
          conn.exec("DELETE FROM recovery_codes WHERE user_id = ?", user_id)
          conn.exec("DELETE FROM sessions WHERE user_id = ?", user_id)
        end
      end

      private def self.secret_for(user_id : Int64) : String?
        stored = Hotdish.db.reader.query_one?("SELECT totp_secret FROM users WHERE id = ?", user_id, as: String?)
        stored.try { |value| Hotdish.secret_box.decrypt(value) }
      end

      private def self.consume(user_id : Int64, code : String, now : Time) : Int64?
        secret = secret_for(user_id)
        return unless secret
        last_step = Hotdish.db.reader.query_one("SELECT totp_last_step FROM users WHERE id = ?", user_id, as: Int64)
        step = TOTP.verify(secret, code, now, after_step: last_step)
        return unless step
        result = Hotdish.db.writer.exec("UPDATE users SET totp_last_step = ? WHERE id = ? AND totp_last_step < ?", step, user_id, step)
        result.rows_affected == 1 ? step : nil
      end
    end
  end
end
