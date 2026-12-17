module Hotdish
  module CLI
    module Commands
      class BackupList
        def initialize(@options : Args::BackupList)
        end

        def call : Int32
          ClientCommands.show(ClientCommands.client.get("/api/v1/vms/#{URI.encode_path_segment(@options.name)}/backups"), @options.json) { |json| Rows.backups(json) }
        end
      end
    end
  end
end
