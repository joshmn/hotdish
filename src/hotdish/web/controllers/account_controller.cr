require "../controller"

module Hotdish
  module Web
    module Controllers
      class AccountController < Controller
        def self.routes : Nil
          Amber::Server.router.draw :web do
            route :get, "/account", AccountController, :show
            route :head, "/account", AccountController, :show
            route :post, "/account/password", AccountController, :update_password
            route :post, "/account/recovery-codes", AccountController, :replace_recovery_codes
            route :get, "/account/totp/setup", AccountController, :totp_setup
            route :head, "/account/totp/setup", AccountController, :totp_setup
            route :post, "/account/totp/setup", AccountController, :enable_totp
          end
        end

        def show : String?
          account_page
        end

        def update_password : String?
          current = context.current_user.as(Hotdish::Auth::Identity)
          existing = RequestData.form(context)["current_password"]? || ""
          replacement = RequestData.form(context)["new_password"]? || ""
          confirmation = RequestData.form(context)["confirm_password"]? || ""
          if replacement != confirmation
            context.response.status_code = 422
            return account_page("The two new passwords don't match.", "password")
          end
          begin
            Hotdish::Auth.validate_password!(replacement)
          rescue error : Hotdish::Auth::ValidationError
            context.response.status_code = 422
            return account_page(error.message.to_s.capitalize + ".", "password")
          end
          verdict = check_password(existing, "auth.password_change")
          return refuse_password(verdict, "password", "That isn't your current password.") unless verdict == :ok
          session_id = current.session_id
          Hotdish::Auth.set_password(current.username, replacement, keep_session_id: session_id)
          Web.set_session_cookie(context, Hotdish::Auth::Sessions.rotate(session_id, true), session_id) if session_id
          Hotdish::Audit.record("auth.password_change", actor(context))
          redirect_with(context, "/account", "success", "Password changed. Every other session is signed out.")
        end

        def replace_recovery_codes : String?
          current = context.current_user.as(Hotdish::Auth::Identity)
          verdict = check_password(RequestData.form(context)["password"]? || "", "auth.recovery_codes_regenerate")
          return refuse_password(verdict, "codes", "That password is wrong.") unless verdict == :ok
          unless Hotdish::Auth::TwoFactor.enabled?(current.user_id)
            return redirect_to("/account/totp/setup")
          end
          codes = Hotdish::Auth::RecoveryCodes.generate(current.user_id)
          Hotdish::Audit.record("auth.recovery_codes_regenerate", actor(context))
          codes_page(codes, false)
        end

        def totp_setup : String?
          current = context.current_user.as(Hotdish::Auth::Identity)
          if Hotdish::Auth::TwoFactor.enabled?(current.user_id)
            return redirect_to(current.totp_verified ? "/account" : "/login/totp")
          end
          setup_page(Hotdish::Auth::TwoFactor.begin_setup(current.user_id, current.session_id.as(Int64)))
        end

        def enable_totp : String?
          current = context.current_user.as(Hotdish::Auth::Identity)
          session_id = current.session_id.as(Int64)
          if Hotdish::Auth::TwoFactor.enabled?(current.user_id)
            return redirect_to(current.totp_verified ? "/account" : "/login/totp", 303)
          end
          secret = Hotdish::Auth::TwoFactor.begin_setup(current.user_id, session_id)
          ip = Web.client_ip(context)
          if Hotdish::Auth::Lockout.locked?(current.username, ip)
            context.response.status_code = 429
            return setup_page(secret, "Too many failed attempts. Try again in a few minutes.")
          end
          code = (RequestData.form(context)["code"]? || "").strip
          unless Hotdish::Auth::TwoFactor.confirm_setup(current.user_id, session_id, code)
            kind = Hotdish::Auth::Lockout.record_failure(current.username, ip)
            unless kind.repeat?
              Hotdish::Audit.record("auth.totp_enable", actor(context), details: {reason: kind.locked? ? "locked out" : "bad code"}, result: Hotdish::Audit::Result::Failed)
            end
            context.response.status_code = 422
            return setup_page(secret, "That code is wrong. If it keeps failing, check that your phone's clock is right.")
          end
          Hotdish::Auth::Lockout.clear(current.username)
          codes = Hotdish::Auth::RecoveryCodes.generate(current.user_id)
          token = Hotdish::Auth::Sessions.verify_totp(session_id)
          Web.set_session_cookie(context, token, session_id)
          if session = Hotdish::Auth::Sessions.find(token)
            context.current_user = Hotdish::Auth::Identity.new(session.user_id, session.username, session.id, session.csrf_token, true)
          end
          Hotdish::Audit.record("auth.totp_enable", actor(context))
          codes_page(codes, true)
        end

        private def account_page(error : String? = nil, error_form : String = "") : String
          title = "Account and 2FA"
          nav = "account"
          user = Hotdish::Auth.find_user(context.current_user.as(Hotdish::Auth::Identity).user_id).as(Hotdish::Auth::User)
          recovery_left = Hotdish::Auth::RecoveryCodes.remaining(user.id)
          minimum_password_length = Hotdish::Auth::MIN_PASSWORD_LENGTH
          recovery_code_count = Hotdish::Auth::RecoveryCodes::COUNT
          application_layout = Presenters::ApplicationLayout.load(context)
          render "account/show.ecr"
        end

        private def setup_page(secret : String, error : String? = nil) : String
          title = "Set up two-factor"
          user = context.current_user.as(Hotdish::Auth::Identity)
          uri = Hotdish::Auth::TOTP.otpauth_uri(secret, user.username)
          qr = begin
            Hotdish::Auth::QR.svg(uri, "QR code that adds this panel to your authenticator app")
          rescue Hotdish::Auth::QR::TooLong
            nil
          end
          public_layout = Presenters::PublicLayout.load(context)
          render "account/totp_setup.ecr", layout: "bare.ecr"
        end

        private def codes_page(codes : Array(String), bare : Bool) : String
          title = "Recovery codes"
          nav = "account"
          continue_path = bare ? "/" : "/account"
          context.response.headers["Cache-Control"] = "no-store"
          if bare
            public_layout = Presenters::PublicLayout.load(context)
            render "account/recovery_codes.ecr", layout: "bare.ecr"
          else
            application_layout = Presenters::ApplicationLayout.load(context)
            render "account/recovery_codes.ecr"
          end
        end

        private def redirect_to(path : String, status : Int32 = 302) : String?
          Web.redirect(context, path, status)
          nil
        end

        private def check_password(password : String, action : String) : Symbol
          current = context.current_user.as(Hotdish::Auth::Identity)
          ip = Web.client_ip(context)
          return :locked if Hotdish::Auth::Lockout.locked?(current.username, ip)
          return :busy unless Hotdish::Auth.bcrypt_limiter.take?
          user = Hotdish::Auth.find_user(current.user_id).as(Hotdish::Auth::User)
          return :ok if Hotdish::Auth.password_matches?(user, password)
          kind = Hotdish::Auth::Lockout.record_failure(current.username, ip)
          unless kind.repeat?
            Hotdish::Audit.record(action, actor(context), details: {reason: kind.locked? ? "locked out" : "bad password"}, result: Hotdish::Audit::Result::Failed)
          end
          :bad
        end

        private def refuse_password(verdict : Symbol, form : String, wrong : String) : String?
          case verdict
          when :locked
            context.response.status_code = 429
            account_page("Too many failed attempts. Try again in a few minutes.", form)
          when :busy
            context.response.status_code = 429
            account_page("Too many password checks at once. Try again in a few seconds.", form)
          when :bad
            context.response.status_code = 401
            account_page(wrong, form)
          end
        end
      end
    end
  end
end
