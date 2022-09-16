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
          user = Hotdish::Auth.find_user(env.current_user.as(CurrentUser).user_id).as(Hotdish::Auth::User)
          recovery_left = Hotdish::Auth::RecoveryCodes.remaining(user.id)
          render "src/views/account/show.ecr", "src/views/layout.ecr"
        end

        def self.setup_page(env : HTTP::Server::Context, secret : String, error : String? = nil) : String
          title = "Set up two-factor"
          user = env.current_user.as(CurrentUser)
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

        def self.password_ok?(env : HTTP::Server::Context, password : String, action : String) : Bool?
          current = env.current_user.as(CurrentUser)
          ip = Web.client_ip(env)
          who = actor(env)
          if Hotdish::Auth::Lockout.locked?(current.username)
            announce = Hotdish::Auth::Lockout.first_refusal?(current.username)
            Hotdish::Auth::Lockout.record(current.username, false, ip)
            Hotdish::Audit.record(action, who, details: {reason: "locked"}, result: Hotdish::Audit::Result::Failed) if announce
            return nil
          end
          user = Hotdish::Auth.find_user(current.user_id).as(Hotdish::Auth::User)
          matches = Hotdish::Auth.password_matches?(user, password)
          unless matches
            Hotdish::Auth::Lockout.record(current.username, false, ip)
            Hotdish::Audit.record(action, who, details: {reason: "bad password"}, result: Hotdish::Audit::Result::Failed)
          end
          matches
        end

        def self.change_password(env : HTTP::Server::Context) : String?
          current = env.current_user.as(CurrentUser)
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
          verdict = password_ok?(env, existing, "auth.password_change")
          if verdict.nil?
            env.response.status_code = 429
            return account_page(env, "Too many failed attempts. Try again in a few minutes.", "password")
          end
          unless verdict
            env.response.status_code = 401
            return account_page(env, "That isn't your current password.", "password")
          end
          Hotdish::Auth.set_password(current.username, replacement, keep_session_id: current.session_id)
          Hotdish::Audit.record("auth.password_change", actor(env))
          redirect_with(env, "/account", "success", "Password changed. Every other session is signed out.")
        end

        def self.regenerate_codes(env : HTTP::Server::Context) : String?
          current = env.current_user.as(CurrentUser)
          verdict = password_ok?(env, env.params.body["password"]? || "", "auth.recovery_codes_regenerate")
          if verdict.nil?
            env.response.status_code = 429
            return account_page(env, "Too many failed attempts. Try again in a few minutes.", "codes")
          end
          unless verdict
            env.response.status_code = 401
            return account_page(env, "That password is wrong.", "codes")
          end
          unless Hotdish::Auth::TwoFactor.enabled?(current.user_id)
            return redirect_to(env, "/account/totp/setup")
          end
          codes = Hotdish::Auth::RecoveryCodes.generate(current.user_id)
          Hotdish::Audit.record("auth.recovery_codes_regenerate", actor(env))
          codes_page(env, codes, false)
        end

        def self.setup_page_or_redirect(env : HTTP::Server::Context) : String?
          current = env.current_user.as(CurrentUser)
          if Hotdish::Auth::TwoFactor.enabled?(current.user_id)
            return redirect_to(env, current.totp_verified ? "/account" : "/login/totp")
          end
          setup_page(env, Hotdish::Auth::TwoFactor.begin_setup(current.user_id))
        end

        def self.confirm_setup(env : HTTP::Server::Context) : String?
          current = env.current_user.as(CurrentUser)
          if Hotdish::Auth::TwoFactor.enabled?(current.user_id)
            return redirect_to(env, current.totp_verified ? "/account" : "/login/totp", 303)
          end
          secret = Hotdish::Auth::TwoFactor.begin_setup(current.user_id)
          ip = Web.client_ip(env)
          who = actor(env)
          if Hotdish::Auth::Lockout.locked?(current.username)
            Hotdish::Auth::Lockout.record(current.username, false, ip)
            env.response.status_code = 429
            return setup_page(env, secret, "Too many failed attempts. Try again in a few minutes.")
          end
          code = (env.params.body["code"]? || "").strip
          unless Hotdish::Auth::TwoFactor.confirm_setup(current.user_id, code)
            Hotdish::Auth::Lockout.record(current.username, false, ip)
            Hotdish::Audit.record("auth.totp_enable", who, details: {reason: "bad code"}, result: Hotdish::Audit::Result::Failed)
            env.response.status_code = 422
            return setup_page(env, secret, "That code is wrong. If it keeps failing, check that your phone's clock is right.")
          end
          Hotdish::Auth::Lockout.record(current.username, true, ip)
          codes = Hotdish::Auth::RecoveryCodes.generate(current.user_id)
          session_id = current.session_id
          if session_id
            token = Hotdish::Auth::Sessions.verify_totp(session_id)
            Web.set_session_cookie(env, token)
            if session = Hotdish::Auth::Sessions.find(token)
              env.current_user = CurrentUser.new(session.user_id, session.username, session.id, session.csrf_token, true)
            end
          end
          Hotdish::Audit.record("auth.totp_enable", who)
          codes_page(env, codes, true)
        end
      end
    end
  end
end
