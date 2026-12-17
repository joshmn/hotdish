module Hotdish
  module CLI
    class PasswordInput
      def password_body(source : String) : Hash(String, JSON::Any)
        case source
        when "generate"
          {"generate_password" => JSON::Any.new(true)}
        when "hash-stdin"
          hash = Prompt.stdin_line.strip
          {"password_hash" => JSON::Any.new(local_check { Hotdish::VMs::Password.check_hash!(hash) })}
        else
          password = source == "stdin" ? Prompt.stdin_line : prompt_password
          {"password_hash" => JSON::Any.new(local_check { Hotdish::VMs::Password.hash(password) })}
        end
      end

      def prompt_password : String
        raise Failure.new("there's no terminal to ask on, so use --password-stdin or --generate-password") unless STDIN.tty?
        Prompt.confirmed_secret("password for the vm's user: ")
      end

      private def local_check(& : -> String) : String
        yield
      rescue error : Hotdish::VMs::ValidationError
        raise Failure.new(error.message.to_s)
      end
    end
  end
end
