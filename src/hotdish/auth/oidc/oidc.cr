require "./client"
require "./attempts"
require "../rate_limiter"

module Hotdish
  module Auth
    module OIDC
      class_property client : Client = Client.new
      class_getter limiter = RateLimiter.new(1.0, 10.0)

      record Started, url : String, browser_token : String
      record Authenticated, user : User, identity : Identity, binding : String

      def self.available? : Bool
        ExternalLogin.available?("oidc") && !Settings.string("auth.oidc.issuer").empty? && Settings.secret_set?("auth.oidc.client_secret")
      end

      def self.start : Started
        raise Error.new("OIDC sign-in is disabled") unless available?
        raise Error.new("too many sign-in attempts; try again in a few seconds") unless limiter.take?
        config = Configuration.load
        state = Sessions.new_token
        nonce = Sessions.new_token
        verifier = Sessions.new_token
        browser = Sessions.new_token
        url = client.authorization_url(config, state, nonce, verifier)
        Attempts.create(state, browser, nonce, verifier, config.fingerprint)
        Started.new(url, browser)
      end

      def self.finish(state : String, browser : String, code : String, provider_error : Bool = false, response_issuer : String? = nil, source_ip : String? = nil) : Authenticated
        attempt = Attempts.consume(state, browser)
        raise Error.new("the provider declined sign-in") if provider_error
        raise Error.new("OIDC sign-in is disabled") unless available?
        raise Error.new("the provider returned no authorization code") if code.empty? || code.bytesize > 8192
        config = Configuration.load
        raise Error.new("sign-in settings changed; start again") unless attempt.configuration_hash == config.fingerprint
        raise Error.new("the response came from the wrong issuer") if response_issuer && response_issuer != config.issuer
        identity = client.exchange(config, code, attempt.nonce, attempt.verifier)
        current = Configuration.load
        raise Error.new("sign-in settings changed; start again") unless current.fingerprint == config.fingerprint
        user = ExternalLogin.authenticate("oidc", identity.login)
        unless user
          Audit.record("auth.login", Audit::Actor.new("oidc", source_ip), details: {method: "oidc", subject: identity.subject, identity: identity.login, reason: "access policy"}, result: Audit::Result::Failed)
          raise Error.new("this identity isn't allowed to sign in: #{identity.login}")
        end
        Authenticated.new(user, identity, config.fingerprint)
      end
    end
  end
end
