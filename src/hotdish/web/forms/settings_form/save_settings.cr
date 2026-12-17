module Hotdish
  module Web
    module Forms
      module SettingsForm
        class SaveSettings
          def initialize(@fields : Array(Field), @params : Hash(String, String), @actor : Hotdish::Audit::Actor, @target : String, @record_values : Bool = false, @clear : Array(String) = [] of String)
          end

          def call : Result
            changes = {} of String => {String, String}
            errors = [] of String
            writes = [] of {Field, String}
            cleared = clearable_secrets(@fields, @clear, errors)
            @fields.each do |field|
              if field.secret?
                next if cleared.includes?(field.key)
                replacement = @params[field.key]?
                next if replacement.nil? || replacement.empty?
                writes << {field, replacement}
                changes[field.key] = {"", ""}
                next
              end
              raw = field.kind == "bool" ? (SettingsForm.truthy?(@params[field.key]?) ? "true" : "false") : (@params[field.key]? || "").strip
              normalized, problem = SettingRules.new.normalize(field, raw)
              if problem
                errors << "#{field.label}: #{problem}"
                next
              end
              previous = SettingsForm.effective(field.key)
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
            audit_changes(@fields, changes, cleared, @actor, @target, @record_values)
            Result.new(changes, errors)
          end

          private def clearable_secrets(fields : Array(Field), clear : Array(String), errors : Array(String)) : Array(String)
            cleared = [] of String
            clear.uniq.each do |key|
              field = fields.find { |candidate| candidate.key == key && candidate.secret? }
              if field
                cleared << key if Settings.secret_set?(key)
              else
                errors << "#{key} can't be cleared."
              end
            end
            cleared
          end

          private def audit_changes(fields : Array(Field), changes : Hash(String, {String, String}), cleared : Array(String), actor : Hotdish::Audit::Actor, target : String, record_values : Bool) : Nil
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
          end
        end
      end
    end
  end
end
