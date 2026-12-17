module Hotdish
  module CLI
    module Commands
      class VmRestart
        def initialize(@options : Args::VMRestart)
        end

        def call : Int32
          api = ClientCommands.client
          name = URI.encode_path_segment(@options.name)
          if @options.cancel
            response = api.post("/api/v1/vms/#{name}/restart/cancel")
            puts(@options.json ? response.to_pretty_json : "cancelled the scheduled restart of #{@options.name}")
            return 0
          end
          if at = @options.at
            response = api.post("/api/v1/vms/#{name}/restart", {"at" => JSON::Any.new(at)})
            if @options.json
              puts response.to_pretty_json
            else
              run_at = response["restart"]["run_at"].as_i64
              puts "#{@options.name} will restart at #{Time.unix(run_at).to_local.to_s("%Y-%m-%d %H:%M %Z")}"
            end
            return 0
          end
          JobOutput.new.job_result(api, api.post("/api/v1/vms/#{name}/restart"), @options.wait, @options.json, "restart #{@options.name}")
        end
      end
    end
  end
end
