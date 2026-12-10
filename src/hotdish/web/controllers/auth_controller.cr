require "crypto/subtle"
require "random/secure"
require "../controller"

module Hotdish
  module Web
    module Controllers
      class AuthController < Controller
        def self.routes : Nil
          get "/login" do |env|
            AuthController.new(env).index
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/login" do |env|
            AuthController.new(env).create
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          get "/login/setup" do |env|
            AuthController.new(env).setup
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/login/setup" do |env|
            AuthController.new(env).create_account
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          get "/login/totp" do |env|
            AuthController.new(env).totp
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/login/totp" do |env|
            AuthController.new(env).verify_totp
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/logout" do |env|
            AuthController.new(env).destroy
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
        end

        def index : String?
          user = context.current_user
          if user.nil? && Hotdish::Auth.setup_needed?
            Web.redirect(context, "/login/setup")
          elsif user.nil?
            login_page
          elsif user.totp_verified
            Web.redirect(context, "/")
          else
            Web.redirect(context, Hotdish::Auth::TwoFactor.enabled?(user.user_id) ? "/login/totp" : "/account/totp/setup")
          end
        end

        def create : String?
          ip = Web.client_ip(context)
          username = (context.params.body["username"]? || "").strip
          password = context.params.body["password"]? || ""
          remember = context.params.body["remember"]? == "1"
          submitted = context.params.body["_csrf"]? || ""
          expected = context.request.cookies[LOGIN_COOKIE]?.try(&.value) || ""
          if expected.empty? || !Crypto::Subtle.constant_time_compare(expected, submitted)
            context.response.status_code = 400
            return login_page("That form expired. Reload the page and try again.", username, remember)
          end
          if Web.insecure_sign_in?(context)
            context.response.status_code = 403
            return login_page(HTTPS_MESSAGE, username, remember)
          end
          if Hotdish::Auth::Lockout.locked?(username, ip) || (Web.public_panel? && Hotdish::Auth::Lockout.source_locked?(ip))
            context.response.status_code = 429
            return login_page(LOCKED_MESSAGE, username, remember)
          end
          unless Hotdish::Auth.bcrypt_limiter.take?
            context.response.status_code = 429
            return login_page(BUSY_MESSAGE, username, remember)
          end
          user = Hotdish::Auth.authenticate(username, password)
          unless user
            who = Hotdish::Audit::Actor.new(Hotdish::Auth::Lockout.key(username).presence || "unknown", ip)
            audit_failure(who, "password", "bad credentials", Hotdish::Auth::Lockout.record_failure(username, ip))
            context.response.status_code = 401
            return login_page("Wrong username or password.", username, remember)
          end
          if previous = context.current_user.try(&.session_id)
            Hotdish::Auth::Sessions.destroy_by_id(previous)
          end
          token, session_id = Hotdish::Auth::Sessions.create(user.id, ip, context.request.headers["User-Agent"]?, remember: remember)
          Web.set_session_cookie(context, token, session_id)
          redirect_to(Hotdish::Auth::TwoFactor.enabled?(user.id) ? "/login/totp" : "/account/totp/setup", 303)
        end

        def setup : String?
          return Web.redirect(context, "/login") unless Hotdish::Auth.setup_needed?
          setup_page
        end

        def create_account : String?
          ip = Web.client_ip(context)
          username = (context.params.body["username"]? || "").strip
          password = context.params.body["password"]? || ""
          confirmation = context.params.body["password_confirmation"]? || ""
          submitted = context.params.body["_csrf"]? || ""
          expected = context.request.cookies[LOGIN_COOKIE]?.try(&.value) || ""
          if expected.empty? || !Crypto::Subtle.constant_time_compare(expected, submitted)
            context.response.status_code = 400
            return setup_page("That form expired. Reload the page and try again.", username)
          end
          return redirect_to("/login", 303) unless Hotdish::Auth.setup_needed?
          if Web.insecure_sign_in?(context)
            context.response.status_code = 403
            return setup_page(HTTPS_MESSAGE, username)
          end
          if password != confirmation
            context.response.status_code = 422
            return setup_page("The passwords don't match.", username)
          end
          begin
            user_id = Hotdish::Auth.create_first_user(username, password)
          rescue error : Hotdish::Auth::ValidationError
            context.response.status_code = 422
            return setup_page(error.message.to_s.capitalize + ".", username)
          rescue Hotdish::Auth::SetupClosedError
            return redirect_with(context, "/login", "info", "This panel already has an account. Sign in with it.")
          end
          name = Hotdish::Auth.normalize_username(username)
          Hotdish::Audit.record("user.create", Hotdish::Audit::Actor.new(name, ip), target: name, details: {via: "first run"})
          token, session_id = Hotdish::Auth::Sessions.create(user_id, ip, context.request.headers["User-Agent"]?)
          Web.set_session_cookie(context, token, session_id)
          redirect_to("/account/totp/setup", 303)
        end

        def totp : String?
          user = context.current_user
          if user.nil?
            Web.redirect(context, "/login")
          elsif user.totp_verified
            Web.redirect(context, "/")
          elsif !Hotdish::Auth::TwoFactor.enabled?(user.user_id)
            Web.redirect(context, "/account/totp/setup")
          else
            totp_page
          end
        end

        def verify_totp : String?
          user = context.current_user
          return redirect_to("/login") unless user
          return redirect_to("/") if user.totp_verified
          return redirect_to("/account/totp/setup") unless Hotdish::Auth::TwoFactor.enabled?(user.user_id)
          ip = Web.client_ip(context)
          who = Hotdish::Audit::Actor.new(user.username, ip)
          code = (context.params.body["code"]? || "").strip
          if Hotdish::Auth::Lockout.locked?(user.username, ip) || (Web.public_panel? && Hotdish::Auth::Lockout.source_locked?(ip))
            context.response.status_code = 429
            return totp_page(LOCKED_MESSAGE)
          end
          recovery = Hotdish::Auth::RecoveryCodes.looks_like_code?(code)
          if recovery && !Hotdish::Auth.bcrypt_limiter.take?
            context.response.status_code = 429
            return totp_page(BUSY_MESSAGE)
          end
          accepted = recovery ? Hotdish::Auth::RecoveryCodes.consume(user.user_id, code) : Hotdish::Auth::TwoFactor.verify(user.user_id, code)
          unless accepted
            audit_failure(who, "totp", recovery ? "bad recovery code" : "bad code", Hotdish::Auth::Lockout.record_failure(user.username, ip))
            context.response.status_code = 401
            return totp_page("That code isn't valid.")
          end
          Hotdish::Auth::Lockout.clear(user.username)
          session_id = user.session_id
          if session_id
            Web.set_session_cookie(context, Hotdish::Auth::Sessions.verify_totp(session_id), session_id)
          end
          Hotdish::Audit.record("auth.login", who, details: {method: recovery ? "recovery code" : "totp"})
          if recovery
            left = Hotdish::Auth::RecoveryCodes.remaining(user.user_id)
            flash(context, "warning", "You used a recovery code to sign in. #{left} #{left == 1 ? "code" : "codes"} left.")
          end
          redirect_to("/", 303)
        end

        def destroy : String?
          user = context.current_user
          if user
            session_id = user.session_id
            Hotdish::Auth::Sessions.destroy_by_id(session_id) if session_id
            Hotdish::Audit.record("auth.logout", actor(context))
          end
          Web.clear_session_cookie(context)
          redirect_with(context, "/login", "success", "Signed out.")
        end

        LOGIN_COOKIE   = "hotdish_login"
        LOCKED_MESSAGE = "Too many failed attempts. Try again in a few minutes."
        HTTPS_MESSAGE  = "This panel is marked as reachable from the internet, so it only signs you in over HTTPS. Open it at its HTTPS address."
        BUSY_MESSAGE   = "Too many sign-in attempts at once. Try again in a few seconds."

        private def login_token : String
          existing = context.request.cookies[LOGIN_COOKIE]?.try(&.value)
          return existing if existing && existing.size == 43
          token = Random::Secure.urlsafe_base64(32, padding: false)
          context.response.cookies << HTTP::Cookie.new(LOGIN_COOKIE, token, path: "/login", secure: Web.secure_cookies?(context), http_only: true, samesite: HTTP::Cookie::SameSite::Lax)
          token
        end

        private def login_page(error : String? = nil, username : String = "", remember : Bool = false) : String
          error ||= HTTPS_MESSAGE if Web.insecure_sign_in?(context)
          title = "Sign in"
          login_csrf = login_token
          env = context
          render "src/views/auth/login.ecr", "src/views/bare.ecr"
        end

        private def setup_page(error : String? = nil, username : String = "") : String
          title = "Create your account"
          login_csrf = login_token
          env = context
          render "src/views/auth/setup.ecr", "src/views/bare.ecr"
        end

        private def totp_page(error : String? = nil) : String
          title = "Two-factor code"
          env = context
          render "src/views/auth/totp.ecr", "src/views/bare.ecr"
        end

        private def audit_failure(who : Hotdish::Audit::Actor, stage : String, reason : String, kind : Hotdish::Auth::Lockout::Failure) : Nil
          return if kind.repeat?
          reason = "locked out" if kind.locked?
          Hotdish::Audit.record("auth.login", who, details: {stage: stage, reason: reason}, result: Hotdish::Audit::Result::Failed)
        end

        private def redirect_to(path : String, status : Int32 = 302) : String?
          Web.redirect(context, path, status)
          nil
        end
      end
    end
  end
end
