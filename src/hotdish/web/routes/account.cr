require "kemal"
require "../helpers"
require "../auth_handler"

module Hotdish
  module Web
    module Routes
      module Account
        extend Helpers

        def self.draw : Nil
          get "/account" do |env|
            account_page(env)
          end

          post "/account/password" do |env|
            change_password(env)
          end

          post "/account/recovery-codes" do |env|
            regenerate_codes(env)
          end

          get "/account/totp/setup" do |env|
            setup_page_or_redirect(env)
          end

          post "/account/totp/setup" do |env|
            confirm_setup(env)
          end
        end

        def self.account_page(env : HTTP::Server::Context, error : String? = nil, error_form : String = "") : String
          title = "Account and 2FA"
          nav = "account"
          user = Hotdish::Auth.find_user(env.current_user.as(Hotdish::Auth::Identity).user_id).as(Hotdish::Auth::User)
          recovery_left = Hotdish::Auth::RecoveryCodes.remaining(user.id)
          render "src/views/account/show.ecr", "src/views/layout.ecr"
        end

        def self.setup_page(env : HTTP::Server::Context, secret : String, error : String? = nil) : String
          title = "Set up two-factor"
          user = env.current_user.as(Hotdish::Auth::Identity)
          uri = Hotdish::Auth::TOTP.otpauth_uri(secret, user.username)
          qr = begin
            Hotdish::Auth::QR.svg(uri, "QR code that adds this panel to your authenticator app")
          rescue Hotdish::Auth::QR::TooLong
            nil
          end
          render "src/views/account/totp_setup.ecr", "src/views/bare.ecr"
        end

        def self.codes_page(env : HTTP::Server::Context, codes : Array(String), bare : Bool) : String
          title = "Recovery codes"
          nav = "account"
          continue_path = bare ? "/" : "/account"
          env.response.headers["Cache-Control"] = "no-store"
          if bare
            render "src/views/account/recovery_codes.ecr", "src/views/bare.ecr"
          else
            render "src/views/account/recovery_codes.ecr", "src/views/layout.ecr"
          end
        end

        def self.redirect_to(env : HTTP::Server::Context, path : String, status : Int32 = 302) : String?
          env.redirect(path, status)
          nil
        end

        def self.check_password(env : HTTP::Server::Context, password : String, action : String) : Symbol
          current = env.current_user.as(Hotdish::Auth::Identity)
          ip = Web.client_ip(env)
          return :locked if Hotdish::Auth::Lockout.locked?(current.username, ip)
          return :busy unless Hotdish::Auth.bcrypt_limiter.take?
          user = Hotdish::Auth.find_user(current.user_id).as(Hotdish::Auth::User)
          return :ok if Hotdish::Auth.password_matches?(user, password)
          kind = Hotdish::Auth::Lockout.record_failure(current.username, ip)
          unless kind.repeat?
            Hotdish::Audit.record(action, actor(env), details: {reason: kind.locked? ? "locked out" : "bad password"}, result: Hotdish::Audit::Result::Failed)
          end
          :bad
        end

        def self.refuse_password(env : HTTP::Server::Context, verdict : Symbol, form : String, wrong : String) : String?
          case verdict
          when :locked
            env.response.status_code = 429
            account_page(env, "Too many failed attempts. Try again in a few minutes.", form)
          when :busy
            env.response.status_code = 429
            account_page(env, "Too many password checks at once. Try again in a few seconds.", form)
          when :bad
            env.response.status_code = 401
            account_page(env, wrong, form)
          end
        end

        def self.change_password(env : HTTP::Server::Context) : String?
          current = env.current_user.as(Hotdish::Auth::Identity)
          existing = env.params.body["current_password"]? || ""
          replacement = env.params.body["new_password"]? || ""
          confirmation = env.params.body["confirm_password"]? || ""
          if replacement != confirmation
            env.response.status_code = 422
            return account_page(env, "The two new passwords don't match.", "password")
          end
          begin
            Hotdish::Auth.validate_password!(replacement)
          rescue error : Hotdish::Auth::ValidationError
            env.response.status_code = 422
            return account_page(env, error.message.to_s.capitalize + ".", "password")
          end
          verdict = check_password(env, existing, "auth.password_change")
          return refuse_password(env, verdict, "password", "That isn't your current password.") unless verdict == :ok
          session_id = current.session_id
          Hotdish::Auth.set_password(current.username, replacement, keep_session_id: session_id)
          Web.set_session_cookie(env, Hotdish::Auth::Sessions.rotate(session_id, true), session_id) if session_id
          Hotdish::Audit.record("auth.password_change", actor(env))
          redirect_with(env, "/account", "success", "Password changed. Every other session is signed out.")
        end

        def self.regenerate_codes(env : HTTP::Server::Context) : String?
          current = env.current_user.as(Hotdish::Auth::Identity)
          verdict = check_password(env, env.params.body["password"]? || "", "auth.recovery_codes_regenerate")
          return refuse_password(env, verdict, "codes", "That password is wrong.") unless verdict == :ok
          unless Hotdish::Auth::TwoFactor.enabled?(current.user_id)
            return redirect_to(env, "/account/totp/setup")
          end
          codes = Hotdish::Auth::RecoveryCodes.generate(current.user_id)
          Hotdish::Audit.record("auth.recovery_codes_regenerate", actor(env))
          codes_page(env, codes, false)
        end

        def self.setup_page_or_redirect(env : HTTP::Server::Context) : String?
          current = env.current_user.as(Hotdish::Auth::Identity)
          if Hotdish::Auth::TwoFactor.enabled?(current.user_id)
            return redirect_to(env, current.totp_verified ? "/account" : "/login/totp")
          end
          setup_page(env, Hotdish::Auth::TwoFactor.begin_setup(current.user_id, current.session_id.as(Int64)))
        end

        def self.confirm_setup(env : HTTP::Server::Context) : String?
          current = env.current_user.as(Hotdish::Auth::Identity)
          session_id = current.session_id.as(Int64)
          if Hotdish::Auth::TwoFactor.enabled?(current.user_id)
            return redirect_to(env, current.totp_verified ? "/account" : "/login/totp", 303)
          end
          secret = Hotdish::Auth::TwoFactor.begin_setup(current.user_id, session_id)
          ip = Web.client_ip(env)
          if Hotdish::Auth::Lockout.locked?(current.username, ip)
            env.response.status_code = 429
            return setup_page(env, secret, "Too many failed attempts. Try again in a few minutes.")
          end
          code = (env.params.body["code"]? || "").strip
          unless Hotdish::Auth::TwoFactor.confirm_setup(current.user_id, session_id, code)
            kind = Hotdish::Auth::Lockout.record_failure(current.username, ip)
            unless kind.repeat?
              Hotdish::Audit.record("auth.totp_enable", actor(env), details: {reason: kind.locked? ? "locked out" : "bad code"}, result: Hotdish::Audit::Result::Failed)
            end
            env.response.status_code = 422
            return setup_page(env, secret, "That code is wrong. If it keeps failing, check that your phone's clock is right.")
          end
          Hotdish::Auth::Lockout.clear(current.username)
          codes = Hotdish::Auth::RecoveryCodes.generate(current.user_id)
          token = Hotdish::Auth::Sessions.verify_totp(session_id)
          Web.set_session_cookie(env, token, session_id)
          if session = Hotdish::Auth::Sessions.find(token)
            env.current_user = Hotdish::Auth::Identity.new(session.user_id, session.username, session.id, session.csrf_token, true)
          end
          Hotdish::Audit.record("auth.totp_enable", actor(env))
          codes_page(env, codes, true)
        end
      end
    end
  end
end
