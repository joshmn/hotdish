module Hotdish
  module CLI
    module Commands
      class IsoDelete
        def initialize(@argv : Array(String))
        end

        def call : Int32
          host = nil
          yes = false
          json = false
          banner = "iso delete <name> --host name [--yes] [--json]"
          parsed = Args.scan(@argv, banner) do |parser|
            parser.on("--host NAME", "host that keeps the ISO") { |value| host = value }
            parser.on("--yes", "skip typing the name to confirm") { yes = true }
            parser.on("--json", "print the raw api response as json") { json = true }
          end
          name = Args.exactly(parsed, 1, banner).first
          target = host.to_s.presence || raise UsageError.new("say which host keeps the ISO with --host")
          api = ClientCommands.client
          listing = api.get("/api/v1/hosts/#{URI.encode_path_segment(target)}/isos")
          entry = Rows.list(listing, "isos").find { |item| Rows.cell(item, "name") == name } || raise Failure.new("#{target} has no ISO called #{name}")
          unless yes
            raise Failure.new("there's no terminal to ask on, so deleting needs --yes") unless STDIN.tty?
            typed = Prompt.line("type #{name} to delete it from #{target}: ")
            raise Failure.new("that isn't the ISO's name, nothing was deleted") unless typed.strip == name
          end
          response = api.post("/api/v1/isos/#{entry["id"].as_i64}/delete", {} of String => String)
          ClientCommands.show(response, json) { |_body| "deleted #{name} from #{target}\n" }
        end
      end
    end
  end
end
