module Hotdish
  module Web
    module Forms
      module ExternalLoginForm
        def self.provider(card_id : String) : String?
          case card_id
          when "tailscale-auth" then "tailscale"
          when "oidc"           then "oidc"
          end
        end

        def self.errors(card_id : String, params : Hash(String, String), clear : Array(String)) : Array(String)
          name = provider(card_id)
          return [] of String unless name
          return [] of String unless SettingsForm.truthy?(params["auth.#{name}.enabled"]?)
          policy = params["auth.#{name}.policy"]?.presence || Settings.string("auth.#{name}.policy")
          return [] of String if policy == "block"
          return ["Choose an existing Hot Dish account."] unless Hotdish::Auth.find_user(params["auth.#{name}.username"]? || "")
          return [] of String unless name == "oidc"
          overrides = params.select { |key, _| key.starts_with?("auth.oidc.") }
          overrides.delete("auth.oidc.client_secret") if overrides["auth.oidc.client_secret"]?.to_s.empty?
          overrides["auth.oidc.client_secret"] = "" if clear.includes?("auth.oidc.client_secret")
          Settings.with_overrides(overrides) { Hotdish::Auth::OIDC::Configuration.load }
          [] of String
        rescue error : Hotdish::Auth::OIDC::Error
          [error.message.to_s.capitalize + "."]
        end
      end
    end
  end
end
