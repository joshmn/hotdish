module Hotdish
  module CLI
    module Commands
      class SnapshotDefaults
        def initialize(@options : Args::SnapshotSchedule)
        end

        def call : Int32
          api = ClientCommands.client
          path = "/api/v1/defaults/snapshots"
          response = @options.changes.empty? ? api.get(path) : api.post(path, @options.changes)
          ClientCommands.show(response, @options.json) { |json| Rows.snapshot_defaults(json) }
        end
      end
    end
  end
end
