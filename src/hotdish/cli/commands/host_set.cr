module Hotdish
  module CLI
    module Commands
      class HostSet
        def initialize(@options : Args::HostSet)
        end

        def call : Int32
          body = {} of String => JSON::Any
          @options.new_vms.try { |value| body["accepts_new_vms"] = JSON::Any.new(value) }
          @options.return_memory.try { |value| body["return_memory"] = JSON::Any.new(value) }
          @options.cpu_mode.try { |value| body["cpu_mode"] = JSON::Any.new(value == "default" ? "" : value) }
          response = ClientCommands.client.patch("/api/v1/hosts/#{URI.encode_path_segment(@options.name)}", body)
          if @options.json
            puts response.to_pretty_json
            return 0
          end
          @options.new_vms.try { |on| puts on ? "#{@options.name} will get new vms" : "#{@options.name} won't get new vms, the ones already on it keep running" }
          @options.return_memory.try { |on| puts on ? "new vms on #{@options.name} will give freed memory back, existing vms keep their own setting" : "new vms on #{@options.name} will hold memory until they stop, existing vms keep their own setting" }
          @options.cpu_mode.try { |mode| puts mode == "default" ? "new vms on #{@options.name} get the cpu model from the defaults page" : "new vms on #{@options.name} get #{mode}, existing vms keep theirs" }
          0
        end
      end
    end
  end
end
