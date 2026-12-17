require "./settings_form/save_settings"
require "./settings_form/setting_rules"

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
          SaveSettings.new(fields, params, actor, target, record_values, clear).call
        end

        def self.normalize(field : Field, raw : String) : {String, String?}
          SettingRules.new.normalize(field, raw)
        end

        def self.rule_check(field : Field, raw : String) : {String, String?}
          SettingRules.new.rule_check(field, raw)
        end

        def self.valid_http_url?(value : String) : Bool
          SettingRules.new.valid_http_url?(value)
        end

        def self.valid_email?(value : String) : Bool
          SettingRules.new.valid_email?(value)
        end

        def self.valid_ip?(value : String) : Bool
          SettingRules.new.valid_ip?(value)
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
