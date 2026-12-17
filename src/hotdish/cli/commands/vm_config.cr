module Hotdish
  module CLI
    module Commands
      class VmConfig
        def initialize(@options : Args::VMConfig)
        end

        def call : Int32
          api = ClientCommands.client
          path = "/api/v1/vms/#{URI.encode_path_segment(@options.name)}/config"
          response = if @options.cpu_mode.nil? && @options.watchdog.nil? && @options.autostart.nil? && @options.return_memory.nil? && @options.numa_node.nil? && @options.numa_strict.nil?
                       api.get(path)
                     else
                       body = {} of String => JSON::Any
                       @options.cpu_mode.try { |value| body["cpu_mode"] = JSON::Any.new(value) }
                       @options.watchdog.try { |value| body["watchdog"] = JSON::Any.new(value) }
                       @options.autostart.try { |value| body["autostart"] = JSON::Any.new(value) }
                       @options.return_memory.try { |value| body["return_memory"] = JSON::Any.new(value) }
                       @options.numa_node.try { |value| body["numa_node"] = JSON::Any.new(value) }
                       @options.numa_strict.try { |value| body["numa_strict"] = JSON::Any.new(value) }
                       api.post(path, body)
                     end
          if @options.json
            puts response.to_pretty_json
            return 0
          end
          puts Rows.vm_config(@options.name, response)
          0
        end
      end
    end
  end
end
