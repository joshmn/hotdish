module Hotdish
  module CLI
    module Commands
      class AuditList
        def initialize(@options : Args::Audit)
        end

        def call : Int32
          query = {"since" => @options.since}
          @options.limit.try { |value| query["limit"] = value.to_s }
          ClientCommands.show(ClientCommands.client.get("/api/v1/audit", query), @options.json) { |json| Rows.audit(json) }
        end
      end
    end
  end
end
