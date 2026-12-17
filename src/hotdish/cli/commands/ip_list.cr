module Hotdish
  module CLI
    module Commands
      class IpList
        def initialize(@options : Args::IPList)
        end

        def call : Int32
          ClientCommands.show(ClientCommands.client.get("/api/v1/ips"), @options.json) { |json| Rows.addresses(json) }
        end
      end
    end
  end
end
