require "kemal"
require "crypto/subtle"
require "random/secure"
require "../helpers"
require "../auth_handler"

module Hotdish
  module Web
    module Routes
      module Auth
        extend Helpers

        LOGIN_COOKIE = "hotdish_login"

        def self.draw : Nil
          get "/login" do |env|
            user = env.current_user
            if user.nil?
              login_page(env)
            elsif user.totp_verified
              env.redirect("/")
            else
              env.redirect(Hotdish::Auth::TwoFactor.enabled?(user.user_id) ? "/login/totp" : "/account/totp/setup")
            end
          end

          post "/login" do |env|
            attempt_login(env)
          end

          get "/login/totp" do |env|
            user = env.current_user
            if user.nil?
              env.redirect("/login")
            elsif user.totp_verified
              env.redirect("/")
            elsif !Hotdish::Auth::TwoFactor.enabled?(user.user_id)
              env.redirect("/account/totp/setup")
            else
              totp_page(env)
            end
          end

          post "/login/totp" do |env|
            attempt_totp(env)
          end

          post "/logout" do |env|
            user = env.current_user
            if user
              session_id = user.session_id
              Hotdish::Auth::Sessions.destroy_by_id(session_id) if session_id
              Hotdish::Audit.record("auth.logout", actor(env))
            end
            Web.clear_session_cookie(env)
            redirect_with(env, "/login", "success", "Signed out.")
          end
        end

        def self.login_token(env : HTTP::Server::Context) : String
          existing = env.request.cookies[LOGIN_COOKIE]?.try(&.value)
          return existing if existing && existing.size == 43
          token = Random::Secure.urlsafe_base64(32, padding: false)
          env.response.cookies << HTTP::Cookie.new(LOGIN_COOKIE, token, path: "/login", secure: Web.https?(env), http_only: true, samesite: HTTP::Cookie::SameSite::Lax)
          token
        end

        def self.login_page(env : HTTP::Server::Context, error : String? = nil, username : String = "") : String
          title = "Sign in"
          login_csrf = login_token(env)
          render "src/views/auth/login.ecr", "src/views/bare.ecr"
        end

        def self.totp_page(env : HTTP::Server::Context, error : String? = nil) : String
          title = "Two-factor code"
          render "src/views/auth/totp.ecr", "src/views/bare.ecr"
        end

        def self.attempt_login(env : HTTP::Server::Context) : String?
          ip = Web.client_ip(env)
          username = (env.params.body["username"]? || "").strip
          password = env.params.body["password"]? || ""
          submitted = env.params.body["_csrf"]? || ""
          expected = env.request.cookies[LOGIN_COOKIE]?.try(&.value) || ""
          unless !expected.empty? && Crypto::Subtle.constant_time_compare(expected, submitted)
            env.response.status_code = 400
            return login_page(env, "That form expired. Reload the page and try again.", username)
          end
          who = Hotdish::Audit::Actor.new(Hotdish::Auth::Lockout.key(username).presence || "unknown", ip)
          if Hotdish::Auth::Lockout.locked?(username)
            announce = Hotdish::Auth::Lockout.first_refusal?(username)
            Hotdish::Auth::Lockout.record(username, false, ip)
            Hotdish::Audit.record("auth.login", who, details: {stage: "password", reason: "locked"}, result: Hotdish::Audit::Result::Failed) if announce
            env.response.status_code = 429
            return login_page(env, "Too many failed attempts. Try again in a few minutes.", username)
          end
          user = Hotdish::Auth.authenticate(username, password)
          unless user
            Hotdish::Auth::Lockout.record(username, false, ip)
            Hotdish::Audit.record("auth.login", who, details: {stage: "password", reason: "bad credentials"}, result: Hotdish::Audit::Result::Failed)
            env.response.status_code = 401
            return login_page(env, "Wrong username or password.", username)
          end
          Hotdish::Auth::Lockout.record(username, true, ip)
          if previous = env.current_user.try(&.session_id)
            Hotdish::Auth::Sessions.destroy_by_id(previous)
          end
          token, _ = Hotdish::Auth::Sessions.create(user.id, ip, env.request.headers["User-Agent"]?)
          Web.set_session_cookie(env, token)
          redirect_to(env, Hotdish::Auth::TwoFactor.enabled?(user.id) ? "/login/totp" : "/account/totp/setup", 303)
        end

        def self.attempt_totp(env : HTTP::Server::Context) : String?
          user = env.current_user
          return redirect_to(env, "/login") unless user
          return redirect_to(env, "/") if user.totp_verified
          return redirect_to(env, "/account/totp/setup") unless Hotdish::Auth::TwoFactor.enabled?(user.user_id)
          ip = Web.client_ip(env)
          who = Hotdish::Audit::Actor.new(user.username, ip)
          code = (env.params.body["code"]? || "").strip
          if Hotdish::Auth::Lockout.locked?(user.username)
            announce = Hotdish::Auth::Lockout.first_refusal?(user.username)
            Hotdish::Auth::Lockout.record(user.username, false, ip)
            Hotdish::Audit.record("auth.login", who, details: {stage: "totp", reason: "locked"}, result: Hotdish::Audit::Result::Failed) if announce
            env.response.status_code = 429
            return totp_page(env, "Too many failed attempts. Try again in a few minutes.")
          end
          recovery = Hotdish::Auth::RecoveryCodes.looks_like_code?(code)
          accepted = recovery ? Hotdish::Auth::RecoveryCodes.consume(user.user_id, code) : Hotdish::Auth::TwoFactor.verify(user.user_id, code)
          unless accepted
            Hotdish::Auth::Lockout.record(user.username, false, ip)
            Hotdish::Audit.record("auth.login", who, details: {stage: "totp", reason: recovery ? "bad recovery code" : "bad code"}, result: Hotdish::Audit::Result::Failed)
            env.response.status_code = 401
            return totp_page(env, "That code isn't valid.")
          end
          Hotdish::Auth::Lockout.record(user.username, true, ip)
          session_id = user.session_id
          if session_id
            Web.set_session_cookie(env, Hotdish::Auth::Sessions.verify_totp(session_id))
          end
          Hotdish::Audit.record("auth.login", who, details: {method: recovery ? "recovery code" : "totp"})
          if recovery
            left = Hotdish::Auth::RecoveryCodes.remaining(user.user_id)
            flash(env, "warning", "You used a recovery code to sign in. #{left} #{left == 1 ? "code" : "codes"} left.")
          end
          redirect_to(env, "/", 303)
        end

        def self.redirect_to(env : HTTP::Server::Context, path : String, status : Int32 = 302) : String?
          env.redirect(path, status)
          nil
        end
      end
    end
  end
end
