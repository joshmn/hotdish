module Hotdish
  module CLI
    module Commands
      class CustomDelete
        def initialize(@argv : Array(String))
        end

        def call : Int32
          yes = false
          json = false
          banner = "image custom delete <id> [--yes] [--json]"
          parsed = Args.scan(@argv, banner) do |parser|
            parser.on("--yes", "skip typing the name to confirm") { yes = true }
            parser.on("--json", "print the raw api response as json") { json = true }
          end
          id = Args.exactly(parsed, 1, banner).first
          unless yes
            raise Failure.new("there's no terminal to ask on, so deleting needs --yes") unless STDIN.tty?
            typed = Prompt.line("type #{id} to delete it: ")
            raise Failure.new("that isn't the id, nothing was deleted") unless typed.strip == id
          end
          response = ClientCommands.client.post("/api/v1/images/custom/#{URI.encode_path_segment(id)}/delete", {} of String => String)
          ClientCommands.show(response, json) { |_body| "deleted #{id}\n" }
        end
      end
    end
  end
end
