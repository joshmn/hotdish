require "crypto/subtle"
require "random/secure"
require "../controller"

module Hotdish
  module Web
    module Controllers
      class AuthController < Controller
        def self.routes : Nil
          Amber::Server.router.draw :web do
            route :get, "/login", AuthController, :index
            route :head, "/login", AuthController, :index
            route :post, "/login", AuthController, :create
            route :post, "/login/tailscale", AuthController, :tailscale
            route :post, "/login/oidc", AuthController, :oidc_start
            route :get, "/login/oidc/callback", AuthController, :oidc_callback
            route :get, "/login/setup", AuthController, :setup
            route :head, "/login/setup", AuthController, :setup
            route :post, "/login/setup", AuthController, :create_account
            route :get, "/login/totp", AuthController, :totp
            route :head, "/login/totp", AuthController, :totp
            route :post, "/login/totp", AuthController, :verify_totp
            route :post, "/logout", AuthController, :destroy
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
          username = (RequestData.form(context)["username"]? || "").strip
          password = RequestData.form(context)["password"]? || ""
          remember = RequestData.form(context)["remember"]? == "1"
          unless login_form_valid?
            context.response.status_code = 400
            return login_page("That form expired. Reload the page and try again.", username, remember)
          end
          if Web.insecure_sign_in?(context)
            context.response.status_code = 403
            return login_page(HTTPS_MESSAGE, username, remember)
          end
          if sign_in_locked?(username, ip)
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

        def tailscale : String?
          context.response.headers["Cache-Control"] = "no-store"
          unless login_form_valid?
            context.response.status_code = 400
            return login_page("That form expired. Reload the page and try again.")
          end
          login = tailscale_login
          user = login.try { |value| Hotdish::Auth::TailscaleLogin.authenticate(value) }
          unless user && login
            context.response.status_code = 403
            return login_page("Tailscale sign-in isn't available for this connection or account.")
          end
          if previous = context.current_user.try(&.session_id)
            Hotdish::Auth::Sessions.destroy_by_id(previous)
          end
          ip = Web.client_ip(context)
          token, session_id = Hotdish::Auth::Sessions.create(user.id, ip, context.request.headers["User-Agent"]?, totp_verified: true, external_provider: "tailscale", external_identity: login)
          Web.set_session_cookie(context, token, session_id)
          Hotdish::Audit.record("auth.login", Hotdish::Audit::Actor.new(user.username, ip), details: {method: "tailscale", tailscale_login: login})
          redirect_to("/", 303)
        end

        def oidc_start : String?
          context.response.headers["Cache-Control"] = "no-store"
          return oidc_error("Open the panel over HTTPS to sign in with OIDC.", 403) unless Web.https?(context)
          return oidc_error("That form expired. Reload the page and try again.", 400) unless login_form_valid?
          started = Hotdish::Auth::OIDC.start
          context.response.cookies << HTTP::Cookie.new(OIDC_COOKIE, started.browser_token, path: "/login/oidc", expires: Time.utc + Hotdish::Auth::OIDC::Attempts::LIFETIME, secure: true, http_only: true, samesite: HTTP::Cookie::SameSite::Lax)
          Web.redirect(context, started.url, 303)
        rescue error : Hotdish::Auth::OIDC::Error
          oidc_error("Sign-in failed: #{error.message}.", 403)
        end

        def oidc_callback : String?
          context.response.headers["Cache-Control"] = "no-store"
          context.response.headers["Referrer-Policy"] = "no-referrer"
          return oidc_error("Open the panel over HTTPS to sign in with OIDC.", 403) unless Web.https?(context)
          params = context.request.query_params
          browser = context.request.cookies[OIDC_COOKIE]?.try(&.value) || ""
          clear_oidc_cookie
          ip = Web.client_ip(context)
          authenticated = Hotdish::Auth::OIDC.finish(params["state"]? || "", browser, params["code"]? || "", params.has_key?("error"), params["iss"]?, source_ip: ip)
          if previous = context.current_user.try(&.session_id)
            Hotdish::Auth::Sessions.destroy_by_id(previous)
          end
          user = authenticated.user
          token, session_id = Hotdish::Auth::Sessions.create(user.id, ip, context.request.headers["User-Agent"]?, totp_verified: true, external_provider: "oidc", external_identity: authenticated.identity.login, external_binding: authenticated.binding)
          Web.set_session_cookie(context, token, session_id)
          Hotdish::Audit.record("auth.login", Hotdish::Audit::Actor.new(user.username, ip), details: {method: "oidc", subject: authenticated.identity.subject, identity: authenticated.identity.login})
          redirect_to("/", 303)
        rescue error : Hotdish::Auth::OIDC::Error
          oidc_error("Sign-in failed: #{error.message}.", 403)
        end

        def setup : String?
          return Web.redirect(context, "/login") unless Hotdish::Auth.setup_needed?
          setup_page
        end

        def create_account : String?
          ip = Web.client_ip(context)
          username = (RequestData.form(context)["username"]? || "").strip
          password = RequestData.form(context)["password"]? || ""
          confirmation = RequestData.form(context)["password_confirmation"]? || ""
          unless login_form_valid?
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
          code = (RequestData.form(context)["code"]? || "").strip
          if sign_in_locked?(user.username, ip)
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
          finish_two_factor(user, recovery, who)
        end

        private def finish_two_factor(user : Hotdish::Auth::Identity, recovery : Bool, who : Hotdish::Audit::Actor) : String?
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
        OIDC_COOKIE    = "hotdish_oidc"
        LOCKED_MESSAGE = "Too many failed attempts. Try again in a few minutes."
        HTTPS_MESSAGE  = "This panel is marked as reachable from the internet, so it only signs you in over HTTPS. Open it at its HTTPS address."
        BUSY_MESSAGE   = "Too many sign-in attempts at once. Try again in a few seconds."

        private def login_form_valid? : Bool
          submitted = RequestData.form(context)["_csrf"]? || ""
          expected = context.request.cookies[LOGIN_COOKIE]?.try(&.value) || ""
          !expected.empty? && Crypto::Subtle.constant_time_compare(expected, submitted)
        end

        private def sign_in_locked?(username : String, ip : String?) : Bool
          Hotdish::Auth::Lockout.locked?(username, ip) || (Web.public_panel? && Hotdish::Auth::Lockout.source_locked?(ip))
        end

        private def login_token : String
          existing = context.request.cookies[LOGIN_COOKIE]?.try(&.value)
          return existing if existing && existing.size == 43
          token = Random::Secure.urlsafe_base64(32, padding: false)
          context.response.cookies << HTTP::Cookie.new(LOGIN_COOKIE, token, path: "/login", secure: Web.secure_cookies?(context), http_only: true, samesite: HTTP::Cookie::SameSite::Lax)
          token
        end

        private def login_page(error : String? = nil, username : String = "", remember : Bool = false) : String
          context.response.headers["Cache-Control"] = "no-store"
          error ||= HTTPS_MESSAGE if Web.insecure_sign_in?(context)
          title = "Sign in"
          login_csrf = login_token
          tailscale_available = tailscale_login.try { |login| !!Hotdish::Auth::TailscaleLogin.authenticate(login) } || false
          oidc_available = Hotdish::Auth::OIDC.available? && Web.https?(context)
          public_layout = Presenters::PublicLayout.load(context)
          render "auth/login.ecr", layout: "bare.ecr"
        end

        private def oidc_error(message : String, status : Int32) : String
          context.response.status_code = status
          login_page(message)
        end

        private def clear_oidc_cookie : Nil
          context.response.cookies << HTTP::Cookie.new(OIDC_COOKIE, "", path: "/login/oidc", expires: Time.unix(0), secure: true, http_only: true, samesite: HTTP::Cookie::SameSite::Lax)
        end

        private def tailscale_login : String?
          return unless Hotdish::Auth::TailscaleLogin.enabled?
          peer = context.request.remote_address.as?(::Socket::IPAddress).try(&.address)
          return unless peer && Web.loopback?(peer) && Web.https?(context)
          return if context.request.headers.has_key?("Tailscale-Funnel-Request")
          values = context.request.headers.get?("Tailscale-User-Login")
          return unless values && values.size == 1
          values.first
        end

        private def setup_page(error : String? = nil, username : String = "") : String
          title = "Create your account"
          minimum_password_length = Hotdish::Auth::MIN_PASSWORD_LENGTH
          login_csrf = login_token
          public_layout = Presenters::PublicLayout.load(context)
          render "auth/setup.ecr", layout: "bare.ecr"
        end

        private def totp_page(error : String? = nil) : String
          title = "Two-factor code"
          public_layout = Presenters::PublicLayout.load(context)
          render "auth/totp.ecr", layout: "bare.ecr"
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
