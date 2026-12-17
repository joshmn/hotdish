module Hotdish
  module CLI
    module Commands
      class VmRescue
        def initialize(@options : Args::VMRescue)
        end

        def call : Int32
          api = ClientCommands.client
          path = "/api/v1/vms/#{URI.encode_path_segment(@options.name)}/rescue"
          case @options.action
          when "show"
            return ClientCommands.show(api.get(path), @options.json) { |json| VmOutput.new.rescue_text(@options.name, json) }
          when "enter"
            response = api.post(path, {"stop" => @options.stop})
            label = "booting #{@options.name} into rescue mode"
          when "boot"
            response = api.post("#{path}/boot")
            label = "booting #{@options.name} into rescue mode again"
          else
            response = api.post("#{path}/leave")
            label = "taking #{@options.name} out of rescue mode"
          end
          code = JobOutput.new.job_result(api, response, @options.wait, @options.json, label)
          if code == 0 && @options.wait && !@options.json && @options.action.in?("enter", "boot")
            puts VmOutput.new.rescue_text(@options.name, api.get(path))
          end
          code
        end
      end
    end
  end
end
