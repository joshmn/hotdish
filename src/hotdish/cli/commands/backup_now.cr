module Hotdish
  module CLI
    module Commands
      class BackupNow
        def initialize(@options : Args::BackupNow)
        end

        def call : Int32
          api = ClientCommands.client
          JobOutput.new.job_result(api, api.post("/api/v1/vms/#{URI.encode_path_segment(@options.name)}/backups"), @options.wait, @options.json, "backing up #{@options.name}")
        end
      end
    end
  end
end
