require "./configuration"

module Hotdish
  module Auth
    module OIDC
      module Attempts
        LIFETIME = 10.minutes
        LIMIT    = 1000

        record Attempt, nonce : String, verifier : String, configuration_hash : String

        def self.create(state : String, browser : String, nonce : String, verifier : String, configuration_hash : String) : Nil
          encrypted = Hotdish.secret_box.encrypt(verifier)
          now = Time.utc.to_unix
          Hotdish.db.transaction do |conn|
            conn.exec("DELETE FROM oidc_login_attempts WHERE expires_at <= ?", now)
            raise Error.new("too many sign-in attempts; try again in a few minutes") if conn.query_one("SELECT COUNT(*) FROM oidc_login_attempts", as: Int64) >= LIMIT
            conn.exec("INSERT INTO oidc_login_attempts (state_hash, browser_hash, nonce, verifier, configuration_hash, expires_at) VALUES (?, ?, ?, ?, ?, ?)", Sessions.hash_token(state), Sessions.hash_token(browser), nonce, encrypted, configuration_hash, now + LIFETIME.total_seconds.to_i64)
          end
        end

        def self.consume(state : String, browser : String) : Attempt
          raise Error.new("that sign-in expired; try again") if state.empty? || browser.empty? || state.bytesize > 128 || browser.bytesize > 128
          row = Hotdish.db.transaction do |conn|
            found = conn.query_one?("SELECT nonce, verifier, configuration_hash FROM oidc_login_attempts WHERE state_hash = ? AND browser_hash = ? AND expires_at > ?", Sessions.hash_token(state), Sessions.hash_token(browser), Time.utc.to_unix, as: {String, String, String})
            conn.exec("DELETE FROM oidc_login_attempts WHERE state_hash = ? AND browser_hash = ?", Sessions.hash_token(state), Sessions.hash_token(browser))
            found
          end
          raise Error.new("that sign-in expired; try again") unless row
          Attempt.new(row[0], Hotdish.secret_box.decrypt(row[1]), row[2])
        end

        def self.purge_expired : Nil
          Hotdish.db.writer.exec("DELETE FROM oidc_login_attempts WHERE expires_at <= ?", Time.utc.to_unix)
        end
      end
    end
  end
end
