require "uri"
require "../../host_hardening/policy"
require "../../remote/remote"
require "../../s3/providers"
require "../../isos/rules"

module Hotdish
  module Web
    module Forms
      module SettingsForm
        record Option, value : String, label : String

        record Field,
          key : String,
          label : String,
          kind : String,
          help : String? = nil,
          options : Array(Option) = [] of Option,
          min : Float64? = nil,
          max : Float64? = nil,
          step : String? = nil,
          rule : String? = nil,
          placeholder : String? = nil do
          def secret? : Bool
            kind == "secret"
          end

          def input_id : String
            "field_" + key.gsub(/[^a-z0-9]/, "_")
          end
        end

        record Card, id : String, title : String, intro : String, fields : Array(Field), test_label : String? = nil, notes : Array(String) = [] of String, warning : String? = nil

        record Result, changes : Hash(String, {String, String}), errors : Array(String) do
          def ok? : Bool
            errors.empty?
          end

          def changed : Array(String)
            changes.keys
          end
        end

        TLS_MODES = [Option.new("starttls", "STARTTLS"), Option.new("implicit", "Implicit TLS"), Option.new("none", "None")]

        def self.effective(key : String) : String
          return Hotdish::S3::Providers.infer(Settings.string("s3.endpoint")) if key == "s3.provider" && Settings.string(key).empty?
          if key == "vm.username" && !Settings.stored?(key)
            image = Hotdish.db.reader.query_one?("SELECT default_username FROM images WHERE name = ?", Settings.string("vm.image"), as: String)
            return image if image
          end
          Settings.string(key)
        end

        def self.current_values(fields : Array(Field)) : Hash(String, String)
          values = {} of String => String
          fields.each { |field| values[field.key] = effective(field.key) unless field.secret? }
          values
        end

        def self.redact(text : String) : String
          secrets = Settings::SECRETS.compact_map { |key| Settings.secret(key) }.reject(&.empty?)
          Shell.redact(text, secrets)
        end

        def self.submitted_values(fields : Array(Field), params : Hash(String, String)) : Hash(String, String)
          values = {} of String => String
          fields.each do |field|
            next if field.secret?
            values[field.key] = field.kind == "bool" ? (truthy?(params[field.key]?) ? "true" : "false") : (params[field.key]? || "").strip
          end
          values
        end

        def self.truthy?(value : String?) : Bool
          !value.nil? && value.in?("true", "on", "1")
        end

        def self.apply(fields : Array(Field), params : Hash(String, String), actor : Hotdish::Audit::Actor, target : String, record_values : Bool = false, clear : Array(String) = [] of String) : Result
          changes = {} of String => {String, String}
          errors = [] of String
          writes = [] of {Field, String}
          cleared = [] of String
          clear.uniq.each do |key|
            field = fields.find { |candidate| candidate.key == key && candidate.secret? }
            if field
              cleared << key if Settings.secret_set?(key)
            else
              errors << "#{key} can't be cleared."
            end
          end
          fields.each do |field|
            if field.secret?
              next if cleared.includes?(field.key)
              replacement = params[field.key]?
              next if replacement.nil? || replacement.empty?
              writes << {field, replacement}
              changes[field.key] = {"", ""}
              next
            end
            raw = field.kind == "bool" ? (truthy?(params[field.key]?) ? "true" : "false") : (params[field.key]? || "").strip
            normalized, problem = normalize(field, raw)
            if problem
              errors << "#{field.label}: #{problem}"
              next
            end
            previous = effective(field.key)
            next if previous == normalized
            writes << {field, normalized}
            changes[field.key] = {previous, normalized}
          end
          return Result.new({} of String => {String, String}, errors) unless errors.empty?
          writes.each do |(field, value)|
            field.secret? ? Settings.set_secret(field.key, value) : Settings.set(field.key, value)
          end
          cleared.each do |key|
            Settings.delete(key)
            changes[key] = {"", ""}
          end
          unless changes.empty?
            names = changes.keys - cleared
            details = if record_values
                        {fields: names, changes: changes.reject { |key, _| fields.find { |field| field.key == key }.try(&.secret?) }.transform_values { |pair| {from: pair[0], to: pair[1]} }}
                      elsif cleared.empty?
                        {fields: names}
                      else
                        {fields: names, cleared: cleared}
                      end
            Hotdish::Audit.record("settings.update", actor, target: target, details: details)
          end
          Result.new(changes, errors)
        end

        def self.normalize(field : Field, raw : String) : {String, String?}
          case field.kind
          when "bool"
            {raw, nil}
          when "int"
            return {"", nil} if raw.empty? && field.rule == "blank"
            number = raw.to_i64?
            return {raw, "enter a whole number"} unless number
            return {raw, "must be at least #{field.min.try(&.to_i64)}"} if field.min && number < field.min.as(Float64)
            return {raw, "must be at most #{field.max.try(&.to_i64)}"} if field.max && number > field.max.as(Float64)
            {number.to_s, nil}
          when "float"
            number = raw.to_f?
            return {raw, "enter a number"} unless number && number.finite?
            return {raw, "must be at least #{field.min}"} if field.min && number < field.min.as(Float64)
            return {raw, "must be at most #{field.max}"} if field.max && number > field.max.as(Float64)
            {number.to_s, nil}
          when "select"
            return {effective(field.key), nil} if raw.empty? && field.rule == "optional"
            field.options.any? { |option| option.value == raw } ? {raw, nil} : {raw, "pick one of the options"}
          else
            rule_check(field, raw)
          end
        end

        def self.rule_check(field : Field, raw : String) : {String, String?}
          case field.rule
          when "url"
            return {raw, nil} if raw.empty?
            valid_http_url?(raw) ? {raw, nil} : {raw, "enter a full URL starting with http:// or https://"}
          when "required"
            raw.empty? ? {raw, "is required"} : {raw, nil}
          when "email"
            raw.empty? || valid_email?(raw) ? {raw, nil} : {raw, "enter a valid email address"}
          when "email_list"
            list = raw.split(/[\s,]+/).reject(&.empty?)
            list.all? { |entry| valid_email?(entry) } ? {list.join(", "), nil} : {raw, "enter email addresses, separated by commas"}
          when "tags"
            list = raw.split(/[\s,]+/).reject(&.empty?)
            return {raw, "enter at least one tag"} if list.empty?
            list.all?(&.matches?(/\Atag:[a-zA-Z][a-zA-Z0-9-]*\z/)) ? {list.join(", "), nil} : {raw, "tags look like tag:hotdish"}
          when "dns"
            list = raw.split(/[\s,]+/).reject(&.empty?)
            return {raw, "enter at least one IP address"} if list.empty?
            list.all? { |entry| valid_ip?(entry) } ? {list.join(","), nil} : {raw, "enter IP addresses, separated by commas"}
          when "iso_folder"
            return {raw, nil} if raw.empty?
            begin
              {IsoRules.check_folder!(raw), nil}
            rescue error : IsoRules::Refused
              {raw, error.message.to_s}
            end
          when "username"
            raw.empty? || raw.matches?(/\A[a-z_][a-z0-9_-]{0,31}\z/) ? {raw, nil} : {raw, "use lowercase letters, numbers, dashes and underscores"}
          when "tailnet"
            raw.matches?(/\A[A-Za-z0-9.@_-]+\z/) ? {raw, nil} : {raw, "use a tailnet name, or - for the default"}
          when "host"
            raw.empty? || raw.matches?(/\A[A-Za-z0-9._:\[\]-]+\z/) ? {raw, nil} : {raw, "enter a host name"}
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
            raw.size > 500 ? {raw, "is too long (500 characters at most)"} : {raw, nil}
          end
        end

        def self.valid_http_url?(value : String) : Bool
          uri = URI.parse(value)
          scheme = uri.scheme
          !!(scheme && scheme.in?("http", "https") && uri.host && !uri.host.to_s.empty?)
        rescue URI::Error
          false
        end

        def self.valid_email?(value : String) : Bool
          value.matches?(/\A[^@\s]+@[^@\s]+\.[^@\s]+\z/)
        end

        def self.valid_ip?(value : String) : Bool
          ::Socket::IPAddress.new(value, 0)
          true
        rescue ::Socket::Error | ArgumentError
          false
        end

        def self.params_hash(params : HTTP::Params) : Hash(String, String)
          hash = {} of String => String
          params.each { |key, value| hash[key] ||= value }
          hash
        end
      end
    end
  end
end
