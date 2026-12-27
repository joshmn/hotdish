require "http/server/handler"
require "crypto/subtle"
require "json"
require "uri"
require "../auth/auth"
require "./current"
require "./helpers"

module Hotdish
  module Web
    SESSION_COOKIE = "hotdish_session"

    def self.https?(env : HTTP::Server::Context) : Bool
      return false unless trusted_proxy?(env)
      forwarded = env.request.headers["X-Forwarded-Proto"]?.try(&.split(',').first.strip.downcase)
      forwarded == "https"
    end

    def self.public_panel? : Bool
      Settings.bool("panel.public")
    end

    def self.direct_local?(env : HTTP::Server::Context) : Bool
      peer = env.request.remote_address.as?(::Socket::IPAddress).try(&.address)
      !peer.nil? && Web.loopback?(peer) && !env.request.headers.has_key?("X-Forwarded-For")
    end

    def self.secure_cookies?(env : HTTP::Server::Context) : Bool
      https?(env) || (public_panel? && !direct_local?(env))
    end

    def self.insecure_sign_in?(env : HTTP::Server::Context) : Bool
      public_panel? && !https?(env) && !direct_local?(env)
    end

    def self.set_session_cookie(env : HTTP::Server::Context, token : String, session_id : Int64) : Nil
      expires = Auth::Sessions.expires_at(session_id) || Time.utc + Auth::Sessions::ABSOLUTE_LIFETIME
      env.response.cookies << HTTP::Cookie.new(SESSION_COOKIE, Auth::CookieSigner.sign(token), path: "/", expires: expires, secure: secure_cookies?(env), http_only: true, samesite: HTTP::Cookie::SameSite::Lax)
    end

    def self.clear_session_cookie(env : HTTP::Server::Context) : Nil
      env.response.cookies << HTTP::Cookie.new(SESSION_COOKIE, "", path: "/", expires: Time.unix(0), secure: secure_cookies?(env), http_only: true, samesite: HTTP::Cookie::SameSite::Lax)
    end

    def self.session_token(env : HTTP::Server::Context) : String?
      signed = env.request.cookies[SESSION_COOKIE]?.try(&.value)
      return if signed.nil? || signed.empty?
      Auth::CookieSigner.verify(signed)
    end

    def self.json_error(env : HTTP::Server::Context, status : Int32, message : String) : Nil
      env.response.status_code = status
      env.response.content_type = "application/json"
      env.response.headers["WWW-Authenticate"] = "Bearer" if status == 401
      env.response.print({error: message}.to_json)
    end

    class AuthHandler
      include HTTP::Handler

      PUBLIC_PREFIXES       = ["/login", "/healthz", "/assets", "/agent", "/join"]
      PENDING_PATHS         = ["/login/totp", "/account/totp/setup", "/logout"]
      SESSION_ONLY_PREFIXES = ["/account", "/monitoring/custom", "/system/tokens", "/api/v1/tokens", "/backups/key"]
      SAFE_METHODS          = ["GET", "HEAD", "OPTIONS"]

      def self.public_path?(path : String) : Bool
        PUBLIC_PREFIXES.any? { |prefix| path == prefix || path.starts_with?("#{prefix}/") }
      end

      def self.same_origin?(env : HTTP::Server::Context) : Bool
        origin = env.request.headers["Origin"]?
        return env.current_user.try(&.api_token?) || false if origin.nil?
        host_header = env.request.headers["Host"]?
        return false if host_header.nil? || host_header.empty?
        origin_uri = URI.parse(origin)
        host_uri = URI.parse("//#{host_header}")
        origin_host = origin_uri.host
        host_name = host_uri.host
        return false if origin_host.nil? || host_name.nil?
        return false unless origin_host.downcase == host_name.downcase
        same_origin_port?(origin_uri, host_uri)
      rescue URI::Error
        false
      end

      private def self.same_origin_port?(origin_uri : URI, host_uri : URI) : Bool
        scheme_port = origin_uri.scheme == "https" ? 443 : 80
        origin_port = origin_uri.port || scheme_port
        host_port = host_uri.port
        host_port ? host_port == origin_port : origin_port == 80 || origin_port == 443
      end

      def call(context : HTTP::Server::Context) : Nil
        if context.request.path == "/api/v1/metrics/push" && context.request.method == "POST"
          key = bearer_token(context.request).try { |raw| Monitoring::Custom.authenticate(raw) }
          return Web.json_error(context, 401, "a valid reporting key is required") unless key
          context.reporting_key = key
          return call_next(context)
        end
        authenticate_panel(context)
      end

      private def authenticate_panel(context : HTTP::Server::Context) : Nil
        path = context.request.path
        public = AuthHandler.public_path?(path)
        bearer = bearer_token(context.request)

        if bearer
          user = token_user(bearer, Web.client_ip(context))
          if user
            context.current_user = user
          elsif !public
            return Web.json_error(context, 401, "that API token is invalid or revoked")
          end
        else
          authenticate_session(context)
        end

        return call_next(context) if public

        user = context.current_user
        return deny(context) unless user

        if user.api_token?
          return Web.json_error(context, 403, "API tokens can't use this endpoint") if session_only?(path)
          return Web.json_error(context, 403, "this token is read only, so it can't make changes") if !user.can_write? && !SAFE_METHODS.includes?(context.request.method)
        elsif !user.totp_verified && !PENDING_PATHS.includes?(path)
          return deny_pending(context, user)
        end

        context.response.headers["Cache-Control"] = "no-store"
        call_next(context)
      end

      private def authenticate_session(context : HTTP::Server::Context) : Nil
        signed = context.request.cookies[SESSION_COOKIE]?
        return unless signed
        token = Web.session_token(context)
        session = token ? Auth::Sessions.find(token) : nil
        if session
          context.current_user = Auth::Identity.new(session.user_id, session.username, session.id, session.csrf_token, session.totp_verified)
        else
          Web.clear_session_cookie(context)
        end
      end

      private def token_user(raw : String, ip : String?) : Auth::Identity?
        token = Auth::APITokens.authenticate(raw, ip: ip)
        return unless token
        owner = Hotdish.db.reader.query_one?("SELECT id, username FROM users ORDER BY id LIMIT 1") { |row| {row.read(Int64), row.read(String)} }
        return unless owner
        Auth::Identity.new(owner[0], owner[1], nil, nil, true, token.name, token.scope)
      end

      private def bearer_token(request : HTTP::Request) : String?
        header = request.headers["Authorization"]?
        return unless header
        scheme, _, value = header.partition(' ')
        return unless scheme.downcase == "bearer"
        value.strip.presence
      end

      private def session_only?(path : String) : Bool
        SESSION_ONLY_PREFIXES.any? { |prefix| path == prefix || path.starts_with?("#{prefix}/") }
      end

      private def api_request?(context : HTTP::Server::Context) : Bool
        context.request.path.starts_with?("/api/") || context.request.headers["Upgrade"]?.try(&.downcase) == "websocket"
      end

      private def deny(context : HTTP::Server::Context) : Nil
        return Web.json_error(context, 401, "sign in or send an API token first") if api_request?(context)
        redirect(context, "/login")
      end

      private def deny_pending(context : HTTP::Server::Context, user : Auth::Identity) : Nil
        return Web.json_error(context, 401, "finish two-factor sign-in first") if api_request?(context)
        redirect(context, Auth::TwoFactor.enabled?(user.user_id) ? "/login/totp" : "/account/totp/setup")
      end

      private def redirect(context : HTTP::Server::Context, path : String) : Nil
        Web.redirect(context, path, context.request.method == "GET" ? 302 : 303)
      end
    end

    class CsrfHandler
      include HTTP::Handler

      HEADER = "X-CSRF-Token"
      FIELD  = "_csrf"
      EXEMPT = ["/login", "/login/tailscale", "/login/oidc"]

      def call(context : HTTP::Server::Context) : Nil
        user = context.current_user
        if user && user.session_id && !AuthHandler::SAFE_METHODS.includes?(context.request.method) && !EXEMPT.includes?(context.request.path)
          expected = user.csrf_token
          supplied = context.request.headers[HEADER]? || RequestData.form(context)[FIELD]? || RequestData.json(context)[FIELD]?.try(&.as_s?)
          unless expected && supplied && Crypto::Subtle.constant_time_compare(expected, supplied)
            context.response.status_code = 403
            context.response.content_type = "text/plain"
            context.response.print("forbidden: the CSRF token is missing or wrong")
            return
          end
        end
        call_next(context)
      end
    end
  end
end
