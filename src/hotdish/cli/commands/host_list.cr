module Hotdish
  module CLI
    module Commands
      class HostList
        def initialize(@options : Args::HostList)
        end

        def call : Int32
          ClientCommands.show(ClientCommands.client.get("/api/v1/hosts"), @options.json) { |json| Rows.hosts(json) }
        end
      end
    end
  end
end
