module Hotdish
  module CLI
    module Commands
      class VmResize
        def initialize(@options : Args::VMResize)
        end

        def call : Int32
          body = {"restart" => JSON::Any.new(@options.restart)}
          @options.vcpus.try { |value| body["vcpus"] = JSON::Any.new(value.to_i64) }
          @options.ram_mb.try { |value| body["ram_mb"] = JSON::Any.new(value) }
          @options.disk_gb.try { |value| body["disk_gb"] = JSON::Any.new(value) }
          api = ClientCommands.client
          JobOutput.new.job_result(api, api.post("/api/v1/vms/#{URI.encode_path_segment(@options.name)}/resize", body), @options.wait, @options.json, "resize #{@options.name}")
        end
      end
    end
  end
end
