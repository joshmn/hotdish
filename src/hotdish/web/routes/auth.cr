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

        LOGIN_COOKIE   = "hotdish_login"
        LOCKED_MESSAGE = "Too many failed attempts. Try again in a few minutes."
        HTTPS_MESSAGE  = "This panel is marked as reachable from the internet, so it only signs you in over HTTPS. Open it at its HTTPS address."
        BUSY_MESSAGE   = "Too many sign-in attempts at once. Try again in a few seconds."

        def self.draw : Nil
          get "/login" do |env|
            user = env.current_user
            if user.nil? && Hotdish::Auth.setup_needed?
              env.redirect("/login/setup")
            elsif user.nil?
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

          get "/login/setup" do |env|
            next env.redirect("/login") unless Hotdish::Auth.setup_needed?
            setup_page(env)
          end

          post "/login/setup" do |env|
            attempt_setup(env)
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
          env.response.cookies << HTTP::Cookie.new(LOGIN_COOKIE, token, path: "/login", secure: Web.secure_cookies?(env), http_only: true, samesite: HTTP::Cookie::SameSite::Lax)
          token
        end

        def self.login_page(env : HTTP::Server::Context, error : String? = nil, username : String = "", remember : Bool = false) : String
          error ||= HTTPS_MESSAGE if Web.insecure_sign_in?(env)
          title = "Sign in"
          login_csrf = login_token(env)
          render "src/views/auth/login.ecr", "src/views/bare.ecr"
        end

        def self.setup_page(env : HTTP::Server::Context, error : String? = nil, username : String = "") : String
          title = "Create your account"
          login_csrf = login_token(env)
          render "src/views/auth/setup.ecr", "src/views/bare.ecr"
        end

        def self.attempt_setup(env : HTTP::Server::Context) : String?
          ip = Web.client_ip(env)
          username = (env.params.body["username"]? || "").strip
          password = env.params.body["password"]? || ""
          confirmation = env.params.body["password_confirmation"]? || ""
          submitted = env.params.body["_csrf"]? || ""
          expected = env.request.cookies[LOGIN_COOKIE]?.try(&.value) || ""
          if expected.empty? || !Crypto::Subtle.constant_time_compare(expected, submitted)
            env.response.status_code = 400
            return setup_page(env, "That form expired. Reload the page and try again.", username)
          end
          return redirect_to(env, "/login", 303) unless Hotdish::Auth.setup_needed?
          if Web.insecure_sign_in?(env)
            env.response.status_code = 403
            return setup_page(env, HTTPS_MESSAGE, username)
          end
          if password != confirmation
            env.response.status_code = 422
            return setup_page(env, "The passwords don't match.", username)
          end
          begin
            user_id = Hotdish::Auth.create_first_user(username, password)
          rescue error : Hotdish::Auth::ValidationError
            env.response.status_code = 422
            return setup_page(env, error.message.to_s.capitalize + ".", username)
          rescue Hotdish::Auth::SetupClosedError
            return redirect_with(env, "/login", "info", "This panel already has an account. Sign in with it.")
          end
          name = Hotdish::Auth.normalize_username(username)
          Hotdish::Audit.record("user.create", Hotdish::Audit::Actor.new(name, ip), target: name, details: {via: "first run"})
          token, session_id = Hotdish::Auth::Sessions.create(user_id, ip, env.request.headers["User-Agent"]?)
          Web.set_session_cookie(env, token, session_id)
          redirect_to(env, "/account/totp/setup", 303)
        end

        def self.totp_page(env : HTTP::Server::Context, error : String? = nil) : String
          title = "Two-factor code"
          render "src/views/auth/totp.ecr", "src/views/bare.ecr"
        end

        def self.attempt_login(env : HTTP::Server::Context) : String?
          ip = Web.client_ip(env)
          username = (env.params.body["username"]? || "").strip
          password = env.params.body["password"]? || ""
          remember = env.params.body["remember"]? == "1"
          submitted = env.params.body["_csrf"]? || ""
          expected = env.request.cookies[LOGIN_COOKIE]?.try(&.value) || ""
          if expected.empty? || !Crypto::Subtle.constant_time_compare(expected, submitted)
            env.response.status_code = 400
            return login_page(env, "That form expired. Reload the page and try again.", username, remember)
          end
          if Web.insecure_sign_in?(env)
            env.response.status_code = 403
            return login_page(env, HTTPS_MESSAGE, username, remember)
          end
          if Hotdish::Auth::Lockout.locked?(username, ip) || (Web.public_panel? && Hotdish::Auth::Lockout.source_locked?(ip))
            env.response.status_code = 429
            return login_page(env, LOCKED_MESSAGE, username, remember)
          end
          unless Hotdish::Auth.bcrypt_limiter.take?
            env.response.status_code = 429
            return login_page(env, BUSY_MESSAGE, username, remember)
          end
          user = Hotdish::Auth.authenticate(username, password)
          unless user
            who = Hotdish::Audit::Actor.new(Hotdish::Auth::Lockout.key(username).presence || "unknown", ip)
            audit_failure(who, "password", "bad credentials", Hotdish::Auth::Lockout.record_failure(username, ip))
            env.response.status_code = 401
            return login_page(env, "Wrong username or password.", username, remember)
          end
          if previous = env.current_user.try(&.session_id)
            Hotdish::Auth::Sessions.destroy_by_id(previous)
          end
          token, session_id = Hotdish::Auth::Sessions.create(user.id, ip, env.request.headers["User-Agent"]?, remember: remember)
          Web.set_session_cookie(env, token, session_id)
          redirect_to(env, Hotdish::Auth::TwoFactor.enabled?(user.id) ? "/login/totp" : "/account/totp/setup", 303)
        end

        def self.audit_failure(who : Hotdish::Audit::Actor, stage : String, reason : String, kind : Hotdish::Auth::Lockout::Failure) : Nil
          return if kind.repeat?
          reason = "locked out" if kind.locked?
          Hotdish::Audit.record("auth.login", who, details: {stage: stage, reason: reason}, result: Hotdish::Audit::Result::Failed)
        end

        def self.attempt_totp(env : HTTP::Server::Context) : String?
          user = env.current_user
          return redirect_to(env, "/login") unless user
          return redirect_to(env, "/") if user.totp_verified
          return redirect_to(env, "/account/totp/setup") unless Hotdish::Auth::TwoFactor.enabled?(user.user_id)
          ip = Web.client_ip(env)
          who = Hotdish::Audit::Actor.new(user.username, ip)
          code = (env.params.body["code"]? || "").strip
          if Hotdish::Auth::Lockout.locked?(user.username, ip) || (Web.public_panel? && Hotdish::Auth::Lockout.source_locked?(ip))
            env.response.status_code = 429
            return totp_page(env, LOCKED_MESSAGE)
          end
          recovery = Hotdish::Auth::RecoveryCodes.looks_like_code?(code)
          if recovery && !Hotdish::Auth.bcrypt_limiter.take?
            env.response.status_code = 429
            return totp_page(env, BUSY_MESSAGE)
          end
          accepted = recovery ? Hotdish::Auth::RecoveryCodes.consume(user.user_id, code) : Hotdish::Auth::TwoFactor.verify(user.user_id, code)
          unless accepted
            audit_failure(who, "totp", recovery ? "bad recovery code" : "bad code", Hotdish::Auth::Lockout.record_failure(user.username, ip))
            env.response.status_code = 401
            return totp_page(env, "That code isn't valid.")
          end
          Hotdish::Auth::Lockout.clear(user.username)
          session_id = user.session_id
          if session_id
            Web.set_session_cookie(env, Hotdish::Auth::Sessions.verify_totp(session_id), session_id)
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
