module Hotdish
  module CLI
    module Commands
      class HostJoinCommand
        def initialize(@options : Args::HostJoinCommand)
        end

        def call : Int32
          body = {"tailscale" => @options.tailscale, "create_bridge" => @options.bridge} of String => String | Bool
          @options.name.try { |value| body["name"] = value }
          response = ClientCommands.client.post("/api/v1/hosts/join", body)
          if @options.json
            puts response.to_pretty_json
            return 0
          end
          puts response["command"].as_s
          STDERR.puts "run that on the new host. it works once and expires after an hour"
          address = response["address"].as_s
          agent = response["agent_url"].as_s
          STDERR.puts address == agent ? "the host has to reach #{address}" : "the host has to reach #{address} and #{agent}"
          response["note"]?.try(&.as_s?).try { |note| STDERR.puts note }
          0
        end
      end
    end
  end
end
