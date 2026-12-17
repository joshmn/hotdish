module Hotdish
  module CLI
    module Commands
      class CustomList
        def initialize(@argv : Array(String))
        end

        def call : Int32
          json = false
          banner = "image custom list [--json]"
          parsed = Args.scan(@argv, banner) { |parser| parser.on("--json", "print the raw api response as json") { json = true } }
          Args.exactly(parsed, 0, banner)
          ClientCommands.show(ClientCommands.client.get("/api/v1/images"), json) { |body| ImageOutput.new.custom_rows(body) }
        end
      end
    end
  end
end
