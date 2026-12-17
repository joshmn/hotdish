module Hotdish
  module CLI
    module Commands
      class VmPassword
        def initialize(@options : Args::VMPassword)
        end

        def call : Int32
          path = "/api/v1/vms/#{URI.encode_path_segment(@options.name)}/password"
          response = if @options.source == "remove"
                       ClientCommands.client.post("#{path}/remove")
                     else
                       ClientCommands.client.post(path, PasswordInput.new.password_body(@options.source))
                     end
          if @options.json
            puts response.to_pretty_json
          elsif generated = response["password"]?.try(&.as_s?)
            puts "new password for #{@options.name}: #{generated}"
            puts "copy it now, hot dish only shows it once"
          else
            puts @options.source == "remove" ? "removed the password on #{@options.name}, only ssh keys can log in now" : "changed the password on #{@options.name}"
          end
          0
        end
      end
    end
  end
end
