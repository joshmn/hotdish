require "uri"
require "digest/sha256"

module Hotdish
  module Auth
    module OIDC
      class Error < Auth::Error
      end

      record Configuration, issuer : String, client_id : String, client_secret : String, callback_url : String, identity_claim : String, token_auth_method : String = "client_secret_basic" do
        def self.load : Configuration
          config = new(Settings.string("auth.oidc.issuer"), Settings.string("auth.oidc.client_id"), Settings.secret("auth.oidc.client_secret") || "", Settings.string("auth.oidc.callback_url"), Settings.string("auth.oidc.identity_claim"), Settings.string("auth.oidc.token_auth_method"))
          config.validate!
          config
        end

        def validate! : Nil
          raise Error.new("enter an HTTPS issuer URL without a query or fragment") unless Configuration.https_url?(issuer) && URI.parse(issuer).query.nil?
          raise Error.new("enter the client ID and client secret") if client_id.empty? || client_secret.empty?
          raise Error.new("the callback URL must use HTTPS and end in /login/oidc/callback") unless Configuration.callback_url?(callback_url)
          raise Error.new("choose subject ID or verified email for identity matching") unless identity_claim.in?("sub", "email")
          raise Error.new("choose a supported token authentication method") unless token_auth_method.in?("client_secret_basic", "client_secret_post")
        end

        def fingerprint : String
          Digest::SHA256.hexdigest({issuer, client_id, client_secret, callback_url, identity_claim, token_auth_method}.to_json)
        end

        def self.https_url?(value : String) : Bool
          uri = URI.parse(value)
          uri.scheme == "https" && !uri.host.to_s.empty? && uri.user.nil? && uri.password.nil? && uri.fragment.nil?
        rescue URI::Error
          false
        end

        def self.callback_url?(value : String) : Bool
          return false unless https_url?(value)
          uri = URI.parse(value)
          uri.path == "/login/oidc/callback" && uri.query.nil?
        end
      end
    end
  end
end
