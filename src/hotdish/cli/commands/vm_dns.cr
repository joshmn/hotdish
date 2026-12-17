module Hotdish
  module CLI
    module Commands
      class VmDns
        def initialize(@options : Args::VMDns)
        end

        def call : Int32
          api = ClientCommands.client
          name = URI.encode_path_segment(@options.name)
          if @options.servers.empty? && !@options.range
            response = api.get("/api/v1/vms/#{name}/config")
            if @options.json
              puts response.to_pretty_json
            else
              puts Rows.vm_dns(@options.name, response)
            end
            return 0
          end
          body = {"dns" => JSON::Any.new(@options.servers.map { |server| JSON::Any.new(server) })}
          JobOutput.new.job_result(api, api.post("/api/v1/vms/#{name}/dns", body), @options.wait, @options.json, "change dns servers on #{@options.name}")
        end
      end
    end
  end
end
