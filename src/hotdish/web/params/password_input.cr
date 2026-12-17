module Hotdish
  module Web
    module Params
      class PasswordInput
        def secret(fields : Fields, key : String) : String?
          value = fields[key]?
          value.is_a?(String) && !value.empty? ? value : nil
        end

        def password_choice(fields : Fields) : PasswordChoice
          mode = Params.text(fields, "password_mode")
          return PasswordChoice.new if mode == "none"
          password = secret(fields, "password")
          password_hash = Params.text(fields, "password_hash")
          generate = Params.bool(Params.text(fields, "generate_password"), false)
          if generate && mode.nil? && (password || password_hash)
            raise Hotdish::VMs::ValidationError.new("send only one of password, password_hash and generate_password")
          end
          if mode == "generate" || generate
            generated = Hotdish::VMs::Password.generate
            return PasswordChoice.new(password: generated, generated: generated)
          end
          if mode == "set"
            raise Hotdish::VMs::ValidationError.new("type a password") unless password
            if fields.has_key?("password_confirm") && secret(fields, "password_confirm") != password
              raise Hotdish::VMs::ValidationError.new("the two passwords don't match")
            end
          end
          PasswordChoice.new(password: password, password_hash: password_hash)
        end
      end
    end
  end
end
