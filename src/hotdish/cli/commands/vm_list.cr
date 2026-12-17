module Hotdish
  module CLI
    module Commands
      class VmList
        def initialize(@options : Args::VMList)
        end

        def call : Int32
          ClientCommands.show(ClientCommands.client.get("/api/v1/vms"), @options.json) { |json| Rows.vms(json) }
        end
      end
    end
  end
end
