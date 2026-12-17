module Hotdish
  module CLI
    module Commands
      class VmMove
        def initialize(@options : Args::VMMove)
        end

        def call : Int32
          api = ClientCommands.client
          name = URI.encode_path_segment(@options.name)
          to = @options.to
          unless to
            return ClientCommands.show(api.get("/api/v1/vms/#{name}/move"), @options.json) { |json| Rows.move_destinations(json) }
          end
          query = {"host" => to}
          @options.address.try { |value| query["address"] = value }
          check = api.get("/api/v1/vms/#{name}/move/check", query)
          plan = check["plan"]? || check
          ready = plan["problems"]?.try(&.as_a?).try(&.empty?) || false
          if @options.json && (@options.check || !ready)
            puts check.to_pretty_json
            return ready ? 0 : 1
          end
          puts Rows.move_plan(plan) unless @options.json
          return(ready ? 0 : 1) if @options.check || !ready
          if plan["manual_network"]?.try(&.as_bool?) && !@options.network_by_hand
            raise Failure.new("hot dish can't write the new address into #{@options.name}, so it won't be reachable after the move until you set the address from its console. run it again with --network-by-hand if that's fine")
          end
          Confirmation.new.confirm_move(@options)
          body = {"host" => JSON::Any.new(to), "confirm_name" => JSON::Any.new(@options.name), "force_off" => JSON::Any.new(@options.force_off), "network_by_hand" => JSON::Any.new(@options.network_by_hand)}
          plan["address"]?.try(&.as_s?).try { |value| body["address"] = JSON::Any.new(value) }
          JobOutput.new.job_result(api, api.post("/api/v1/vms/#{name}/move", body), @options.wait, @options.json, "moving #{@options.name} to #{plan["target_name"]?.try(&.as_s?) || to}")
        end
      end
    end
  end
end
