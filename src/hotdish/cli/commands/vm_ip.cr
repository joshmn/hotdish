module Hotdish
  module CLI
    module Commands
      class VmIp
        def initialize(@options : Args::VMIP)
        end

        def call : Int32
          api = ClientCommands.client
          body = {"address" => @options.address}
          @options.family.try { |family| body["family"] = family.to_s }
          JobOutput.new.job_result(api, api.post("/api/v1/vms/#{URI.encode_path_segment(@options.name)}/ip", body), @options.wait, @options.json, "change ip for #{@options.name}")
        end
      end
    end
  end
end
