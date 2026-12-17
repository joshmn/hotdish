module Hotdish
  module CLI
    module Commands
      class VmCreateIso
        def initialize(@options : Args::VMCreate)
        end

        def call : Int32
          body = {
            "name"      => JSON::Any.new(@options.name),
            "iso"       => JSON::Any.new(@options.iso.not_nil!),
            "protected" => JSON::Any.new(@options.protected),
          }
          @options.host.try { |value| body["host"] = JSON::Any.new(value) }
          @options.drivers.try { |value| body["drivers"] = JSON::Any.new(value) }
          @options.system.try { |value| body["system"] = JSON::Any.new(value) }
          @options.firmware.try { |value| body["firmware"] = JSON::Any.new(value) }
          @options.tpm.try { |value| body["tpm"] = JSON::Any.new(value) }
          @options.vcpus.try { |value| body["vcpus"] = JSON::Any.new(value.to_i64) }
          @options.ram_mb.try { |value| body["ram_mb"] = JSON::Any.new(value) }
          @options.disk_gb.try { |value| body["disk_gb"] = JSON::Any.new(value) }
          @options.address.try { |value| body["address"] = JSON::Any.new(value) }
          body["firewalls"] = JSON::Any.new(@options.firewalls.map { |value| JSON::Any.new(value) }) unless @options.firewalls.empty?
          api = ClientCommands.client
          ClientCommands.job_result(api, api.post("/api/v1/vms/iso", body), @options.wait, @options.json, "creating #{@options.name} from #{@options.iso}")
        end
      end
    end
  end
end
