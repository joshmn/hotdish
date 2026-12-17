module Hotdish
  module Web
    module Forms
      module SettingsForm
        class SettingRules
          def normalize(field : Field, raw : String) : {String, String?}
            case field.kind
            when "bool"
              {raw, nil}
            when "int"
              normalize_int(field, raw)
            when "float"
              normalize_float(field, raw)
            when "select"
              return {SettingsForm.effective(field.key), nil} if raw.empty? && field.rule == "optional"
              field.options.any? { |option| option.value == raw } ? {raw, nil} : {raw, "pick one of the options"}
            else
              rule_check(field, raw)
            end
          end

          private def normalize_int(field : Field, raw : String) : {String, String?}
            return {"", nil} if raw.empty? && field.rule == "blank"
            number = raw.to_i64?
            return {raw, "enter a whole number"} unless number
            return {raw, "must be at least #{field.min.try(&.to_i64)}"} if field.min && number < field.min.as(Float64)
            return {raw, "must be at most #{field.max.try(&.to_i64)}"} if field.max && number > field.max.as(Float64)
            {number.to_s, nil}
          end

          private def normalize_float(field : Field, raw : String) : {String, String?}
            number = raw.to_f?
            return {raw, "enter a number"} unless number && number.finite?
            return {raw, "must be at least #{field.min}"} if field.min && number < field.min.as(Float64)
            return {raw, "must be at most #{field.max}"} if field.max && number > field.max.as(Float64)
            {number.to_s, nil}
          end

          def rule_check(field : Field, raw : String) : {String, String?}
            case field.rule
            when "existing_user", "tailscale_logins", "oidc_identities"
              identity_rule(field, raw)
            when "oidc_issuer", "oidc_callback"
              oidc_url_rule(field, raw)
            when "url", "email", "email_list"
              contact_rule(field, raw)
            when "tags", "dns"
              network_list_rule(field, raw)
            when "username", "tailnet", "host", "panel_name"
              name_rule(field, raw)
            when "iso_folder", "ip_list", "firewall_list", "agent_url"
              integration_rule(field, raw)
            when "required"
              raw.empty? ? {raw, "is required"} : {raw, nil}
            else
              raw.size > 500 ? {raw, "is too long (500 characters at most)"} : {raw, nil}
            end
          end

          private def identity_rule(field : Field, raw : String) : {String, String?}
            case field.rule
            when "existing_user"
              return {raw, nil} if raw.empty?
              name = Hotdish::Auth.normalize_username(raw)
              Hotdish::Auth.find_user(name) ? {name, nil} : {raw, "enter an existing Hot Dish username"}
            when "tailscale_logins"
              list = raw.split(/[\s,]+/).reject(&.empty?).uniq!
              valid = raw.bytesize <= 2000 && list.all? { |login| Hotdish::Auth::TailscaleLogin.valid_login?(login) }
              valid ? {list.join(", "), nil} : {raw, "enter exact ASCII Tailscale login names, separated by commas, without wildcards"}
            when "oidc_identities"
              list = raw.split(/[\s,]+/).reject(&.empty?).uniq!
              valid = raw.bytesize <= 2000 && list.all? { |login| Hotdish::Auth::ExternalLogin.valid_identity?(login) }
              valid ? {list.join(", "), nil} : {raw, "enter exact identities, separated by commas, without wildcards"}
            else
              {raw, nil}
            end
          end

          private def oidc_url_rule(field : Field, raw : String) : {String, String?}
            case field.rule
            when "oidc_issuer"
              raw.empty? || (Hotdish::Auth::OIDC::Configuration.https_url?(raw) && URI.parse(raw).query.nil?) ? {raw, nil} : {raw, "enter an HTTPS issuer URL without a query or fragment"}
            when "oidc_callback"
              raw.empty? || Hotdish::Auth::OIDC::Configuration.callback_url?(raw) ? {raw, nil} : {raw, "enter an HTTPS URL ending in /login/oidc/callback"}
            else
              {raw, nil}
            end
          end

          private def contact_rule(field : Field, raw : String) : {String, String?}
            case field.rule
            when "url"
              return {raw, nil} if raw.empty?
              valid_http_url?(raw) ? {raw, nil} : {raw, "enter a full URL starting with http:// or https://"}
            when "email"
              raw.empty? || valid_email?(raw) ? {raw, nil} : {raw, "enter a valid email address"}
            when "email_list"
              list = raw.split(/[\s,]+/).reject(&.empty?)
              list.all? { |entry| valid_email?(entry) } ? {list.join(", "), nil} : {raw, "enter email addresses, separated by commas"}
            else
              {raw, nil}
            end
          end

          private def network_list_rule(field : Field, raw : String) : {String, String?}
            case field.rule
            when "tags"
              list = raw.split(/[\s,]+/).reject(&.empty?)
              return {raw, "enter at least one tag"} if list.empty?
              list.all?(&.matches?(/\Atag:[a-zA-Z][a-zA-Z0-9-]*\z/)) ? {list.join(", "), nil} : {raw, "tags look like tag:hotdish"}
            when "dns"
              list = raw.split(/[\s,]+/).reject(&.empty?)
              return {raw, "enter at least one IP address"} if list.empty?
              list.all? { |entry| valid_ip?(entry) } ? {list.join(","), nil} : {raw, "enter IP addresses, separated by commas"}
            else
              {raw, nil}
            end
          end

          private def name_rule(field : Field, raw : String) : {String, String?}
            case field.rule
            when "username"
              raw.empty? || raw.matches?(/\A[a-z_][a-z0-9_-]{0,31}\z/) ? {raw, nil} : {raw, "use lowercase letters, numbers, dashes and underscores"}
            when "tailnet"
              raw.matches?(/\A[A-Za-z0-9.@_-]+\z/) ? {raw, nil} : {raw, "use a tailnet name, or - for the default"}
            when "panel_name"
              name = raw.empty? ? Settings::DEFAULTS[field.key] : raw.downcase
              name.matches?(/\A[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\z/) ? {name, nil} : {raw, "use letters, numbers and dashes, 63 characters at most"}
            when "host"
              raw.empty? || raw.matches?(/\A[A-Za-z0-9._:\[\]-]+\z/) ? {raw, nil} : {raw, "enter a host name"}
            else
              {raw, nil}
            end
          end

          private def integration_rule(field : Field, raw : String) : {String, String?}
            case field.rule
            when "iso_folder"
              return {raw, nil} if raw.empty?
              begin
                {IsoRules.check_folder!(raw), nil}
              rescue error : IsoRules::Refused
                {raw, error.message.to_s}
              end
            when "ip_list"
              begin
                {Hotdish::HostHardening::Policy.normalize("ssh_allow", raw), nil}
              rescue error : Hotdish::HostHardening::ChoiceError
                {raw, error.message.to_s}
              end
            when "firewall_list"
              begin
                {Hotdish::HostHardening::Policy.normalize("firewall_allow", raw), nil}
              rescue error : Hotdish::HostHardening::ChoiceError
                {raw, error.message.to_s}
              end
            when "agent_url"
              return {raw, nil} if raw.empty?
              begin
                {Hotdish::Remote.public_url_for(raw), nil}
              rescue error : Hotdish::Remote::Error
                {raw, error.message.to_s}
              end
            else
              {raw, nil}
            end
          end

          def valid_http_url?(value : String) : Bool
            uri = URI.parse(value)
            scheme = uri.scheme
            !!(scheme && scheme.in?("http", "https") && uri.host && !uri.host.to_s.empty?)
          rescue URI::Error
            false
          end

          def valid_email?(value : String) : Bool
            value.matches?(/\A[^@\s]+@[^@\s]+\.[^@\s]+\z/)
          end

          def valid_ip?(value : String) : Bool
            ::Socket::IPAddress.new(value, 0)
            true
          rescue ::Socket::Error | ArgumentError
            false
          end
        end
      end
    end
  end
end
