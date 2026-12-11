require "./errors"
require "./base32"
require "./totp"
require "./qr"
require "./sessions"
require "./users"
require "./tailscale_login"
require "./oidc/oidc"
require "./cookie_signer"
require "./two_factor"
require "./recovery_codes"
require "./lockout"
require "./api_tokens"
require "../runtime"
require "./rate_limiter"

module Hotdish
  module Auth
    def self.start : Nil
      Sessions.on_revoke = ->(session_id : Int64) { Hotdish::Realtime::Terminal.close_for_session(session_id) }
      Runtime.every(1.hour, "auth-purge") do
        Sessions.purge_expired
        Lockout.purge
        OIDC::Attempts.purge_expired
      end
    end
  end
end
