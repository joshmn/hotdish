module Hotdish
  module CLI
    module Commands
      class Enroll
        def initialize(@options : Args::Enroll)
        end

        def call : Int32
          Server.make_directories(Role::Agent)
          token = @options.token
          token = Prompt.stdin_line if @options.token_stdin || token.nil?
          result = Remote::Agent.enroll(@options.panel, token)
          puts "enrolled as #{result.host_name} (host #{result.host_id}), panel fingerprint #{result.controller_fingerprint}"
          puts "start the service and the host comes online"
          0
        end
      end
    end
  end
end
