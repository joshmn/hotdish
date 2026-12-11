require "./users"
require "./external_login"

module Hotdish
  module Auth
    module TailscaleLogin
      def self.enabled? : Bool
        ExternalLogin.available?("tailscale")
      end

      def self.authenticate(login : String) : User?
        return unless enabled?
        return unless valid_login?(login)
        ExternalLogin.authenticate("tailscale", login)
      end

      def self.valid_login?(login : String) : Bool
        !login.empty? && login.bytesize <= 254 && login.ascii_only? && !login.matches?(/[\s,\x00-\x1f\x7f*?=]/)
      end
    end
  end
end
