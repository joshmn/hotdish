module Hotdish
  module CLI
    module Commands
      class BackupRestore
        def initialize(@options : Args::BackupRestore)
        end

        def call : Int32
          api = ClientCommands.client
          if name = @options.as_name
            body = {"mode" => "new", "as" => name}
            @options.host.try { |host| body["host"] = host }
            @options.address.try { |address| body["address"] = address }
            label = "restoring backup #{@options.id} as #{name}#{@options.host.try { |host| " on #{host}" }}"
          else
            confirm = @options.confirm || Confirmation.new.ask_vm_name
            body = {"mode" => "in_place", "confirm" => confirm}
            label = "restoring backup #{@options.id} over #{confirm}"
          end
          JobOutput.new.job_result(api, api.post("/api/v1/backups/#{@options.id}/restore", body), @options.wait, @options.json, label)
        end
      end
    end
  end
end
