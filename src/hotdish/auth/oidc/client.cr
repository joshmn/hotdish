require "jwt"
require "jwt/jwks"
require "./configuration"
require "./transport"

module Hotdish
  module Auth
    module OIDC
      class Keys < JWT::JWKS
        def initialize(@transport : Transport)
          super()
        end

        def fetch_oidc_metadata(issuer : String) : JWT::JWKS::OIDCMetadata
          metadata = JWT::JWKS::OIDCMetadata.from_json(@transport.request("GET", "#{issuer.rstrip('/')}/.well-known/openid-configuration"))
          raise Error.new("the discovery issuer doesn't match the configured issuer") unless metadata.issuer == issuer
          metadata
        end

        def fetch_jwks(jwks_uri : String, force_refresh : Bool = false) : JWT::JWKS::JWKSet
          JWT::JWKS::JWKSet.from_json(@transport.request("GET", jwks_uri))
        end
      end

      record Identity, subject : String, login : String

      class Client
        def initialize(@transport : Transport = Transport.new)
          @keys = Keys.new(@transport)
        end

        def authorization_url(config : Configuration, state : String, nonce : String, verifier : String) : String
          metadata = @keys.fetch_oidc_metadata(config.issuer)
          endpoint = metadata.authorization_endpoint || raise Error.new("the provider has no authorization endpoint")
          raise Error.new("the authorization endpoint must use HTTPS") unless Configuration.https_url?(endpoint)
          uri = URI.parse(endpoint)
          params = uri.query_params
          params["client_id"] = config.client_id
          params["redirect_uri"] = config.callback_url
          params["response_type"] = "code"
          params["response_mode"] = "query"
          params["scope"] = "openid profile email"
          params["state"] = state
          params["nonce"] = nonce
          params["code_challenge"] = Base64.urlsafe_encode(Digest::SHA256.digest(verifier), padding: false)
          params["code_challenge_method"] = "S256"
          uri.query = params.to_s
          uri.to_s
        rescue JSON::Error | ArgumentError
          raise Error.new("the identity provider returned invalid discovery information")
        end

        def exchange(config : Configuration, code : String, nonce : String, verifier : String) : Identity
          metadata = @keys.fetch_oidc_metadata(config.issuer)
          endpoint = metadata.token_endpoint || raise Error.new("the provider has no token endpoint")
          params = {"grant_type" => "authorization_code", "code" => code, "redirect_uri" => config.callback_url, "code_verifier" => verifier}
          headers = HTTP::Headers{"Content-Type" => "application/x-www-form-urlencoded", "Accept" => "application/json"}
          if config.token_auth_method == "client_secret_post"
            params["client_id"] = config.client_id
            params["client_secret"] = config.client_secret
          else
            credentials = "#{URI.encode_www_form(config.client_id)}:#{URI.encode_www_form(config.client_secret)}"
            headers["Authorization"] = "Basic #{Base64.strict_encode(credentials)}"
          end
          response = @transport.request("POST", endpoint, headers, HTTP::Params.encode(params))
          token = JSON.parse(response)["id_token"].as_s
          verify(config, token, nonce)
        rescue JSON::Error | KeyError | TypeCastError | ArgumentError
          raise Error.new("the identity provider returned an invalid token response")
        end

        def verify(config : Configuration, token : String, nonce : String) : Identity
          raise Error.new("the identity token is too large") if token.bytesize > 32_768
          unverified, header = JWT.decode(token, verify: false, validate: false)
          raise Error.new("the identity token has the wrong issuer") unless unverified["iss"]?.try(&.as_s?) == config.issuer
          raise Error.new("the identity token uses an unsupported algorithm") unless header["alg"]?.try(&.as_s?).in?("RS256", "ES256")
          raise Error.new("expected an identity token") unless header["typ"]?.try(&.as_s?).in?(nil, "JWT", "jwt")
          claims = @keys.validate(token, issuer: config.issuer, audience: config.client_id) || raise Error.new("the identity token couldn't be verified")
          validate_claims!(claims, config, nonce)
          subject = claims["sub"].as_s
          login = config.identity_claim == "email" ? verified_email(claims) : subject
          raise Error.new("the provider returned an unsupported identity") unless ExternalLogin.valid_identity?(login)
          Identity.new(subject, login)
        rescue JWT::Error | JSON::Error | KeyError | TypeCastError | ArgumentError | Base64::Error | OpenSSL::Error
          raise Error.new("the identity token couldn't be verified")
        end

        private def validate_claims!(claims : JSON::Any, config : Configuration, nonce : String) : Nil
          now = Time.utc.to_unix
          raise Error.new("the identity token has expired") unless claims["exp"].as_i64 > now
          issued = claims["iat"].as_i64
          raise Error.new("the identity token has an invalid issue time") if issued > now + 60 || issued > claims["exp"].as_i64
          subject = claims["sub"].as_s
          raise Error.new("the identity token has no subject") if subject.empty? || subject.bytesize > 255
          raise Error.new("the identity token has the wrong nonce") unless Crypto::Subtle.constant_time_compare(nonce, claims["nonce"].as_s)
          audiences = claims["aud"].as_a?
          party = claims["azp"]?.try(&.as_s?)
          if (audiences && audiences.size > 1) || claims.as_h.has_key?("azp")
            raise Error.new("the identity token has the wrong authorized party") unless party == config.client_id
          end
        end

        private def verified_email(claims : JSON::Any) : String
          raise Error.new("the provider must verify the email address") unless claims["email_verified"]?.try(&.as_bool?) == true
          claims["email"].as_s
        end
      end
    end
  end
end
