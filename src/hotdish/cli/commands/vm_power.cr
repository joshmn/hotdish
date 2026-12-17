module Hotdish
  module CLI
    module Commands
      class VmPower
        def initialize(@options : Args::VMPower)
        end

        def call : Int32
          api = ClientCommands.client
          name = URI.encode_path_segment(@options.name)
          case @options.action
          when "delete"
            Confirmation.new.confirm_delete(@options)
            response = api.post("/api/v1/vms/#{name}/delete", {"confirm_name" => @options.name})
          when "stop"
            response = api.post("/api/v1/vms/#{name}/#{@options.force ? "force-off" : "stop"}")
          else
            response = api.post("/api/v1/vms/#{name}/#{@options.action}")
          end
          JobOutput.new.job_result(api, response, @options.wait, @options.json, "#{@options.action} #{@options.name}")
        end
      end
    end
  end
end
