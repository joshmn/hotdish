module Hotdish
  module CLI
    module Commands
      class VmExec
        def initialize(@options : Args::VMExec)
        end

        def call : Int32
          response = ClientCommands.client.post("/api/v1/vms/#{URI.encode_path_segment(@options.name)}/exec", {"command" => @options.command})
          if @options.json
            puts response.to_pretty_json
          else
            STDOUT.print response["stdout"]?.try(&.as_s?) || ""
            STDERR.print response["stderr"]?.try(&.as_s?) || ""
          end
          VmOutput.new.exec_exit_code(response, @options.json)
        end
      end
    end
  end
end
