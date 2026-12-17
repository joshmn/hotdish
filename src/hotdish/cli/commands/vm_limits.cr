module Hotdish
  module CLI
    module Commands
      class VmLimits
        def initialize(@options : Args::VMLimits)
        end

        def call : Int32
          api = ClientCommands.client
          path = "/api/v1/vms/#{URI.encode_path_segment(@options.name)}/limits"
          response = if @options.values.empty? && !@options.none
                       api.get(path)
                     else
                       body = @options.values.transform_values { |value| JSON::Any.new(value) }
                       body["none"] = JSON::Any.new(true) if @options.none
                       api.post(path, body)
                     end
          if @options.json
            puts response.to_pretty_json
            return 0
          end
          limits = response["limits"]
          Args::LIMIT_FLAGS.each do |flag, (key, help)|
            value = limits[key]?.try(&.as_i64?) || 0_i64
            puts "#{flag}: #{value == 0 ? "no limit" : value.to_s} (#{help})"
          end
          0
        end
      end
    end
  end
end
