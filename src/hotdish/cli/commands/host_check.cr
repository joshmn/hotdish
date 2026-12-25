module Hotdish
  module CLI
    module Commands
      class HostCheck
        def initialize(@options : Args::HostCheck)
        end

        def call(api : Client = ClientCommands.client) : Int32
          response = api.post("/api/v1/hosts/#{URI.encode_path_segment(@options.name)}/health/check", {} of String => String)
          status = response["status"].as_s
          if @options.json
            puts response.to_pretty_json
          else
            puts "#{@options.name}  #{status}"
            response["readings"].as_a.each do |row|
              puts "#{row["status"].as_s.ljust(8)} #{row["name"]}  #{row["value"]}  #{row["detail"]}"
            end
          end
          status == "passed" ? 0 : 1
        end
      end
    end
  end
end
