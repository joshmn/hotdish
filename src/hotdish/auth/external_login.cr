require "./users"

module Hotdish
  module Auth
    module ExternalLogin
      PROVIDERS = {"tailscale", "oidc"}

      def self.available?(provider : String) : Bool
        PROVIDERS.includes?(provider) && Settings.bool("auth.#{provider}.enabled") && policy(provider).in?("allowlist", "all")
      end

      def self.policy(provider : String) : String
        Settings.get("auth.#{provider}.policy", "allowlist")
      end

      def self.allowed?(provider : String, identity : String) : Bool
        return false unless available?(provider) && valid_identity?(identity)
        return false if Settings.list("auth.#{provider}.blocked_logins").includes?(identity)
        policy(provider) == "all" || Settings.list("auth.#{provider}.allowed_logins").includes?(identity)
      end

      def self.authenticate(provider : String, identity : String) : User?
        return unless allowed?(provider, identity)
        Auth.find_user(Settings.string("auth.#{provider}.username"))
      end

      def self.valid_identity?(identity : String) : Bool
        !identity.empty? && identity.bytesize <= 254 && !identity.matches?(/[\s,\x00-\x1f\x7f*]/)
      end

      def self.session_allowed?(provider : String?, identity : String?, binding : String?, username : String) : Bool
        return true unless provider
        return false unless identity && allowed?(provider, identity)
        return false unless Auth.normalize_username(Settings.string("auth.#{provider}.username")) == username
        provider != "oidc" || binding == OIDC::Configuration.load.fingerprint
      rescue OIDC::Error
        false
      end
    end
  end
end
