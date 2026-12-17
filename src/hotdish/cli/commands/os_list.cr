module Hotdish
  module CLI
    module Commands
      class OsList
        def initialize(@argv : Array(String))
        end

        def call : Int32
          json = false
          all = false
          banner = "os list [--all] [--json]"
          parsed = Args.scan(@argv, banner) do |parser|
            parser.on("--all", "include systems that are switched off") { all = true }
            parser.on("--json", "print the raw api response as json") { json = true }
          end
          Args.exactly(parsed, 0, banner)
          api = ClientCommands.client
          if all
            ClientCommands.show(api.get("/api/v1/images"), json) { |body| ImageOutput.new.all_systems(body) }
          else
            ClientCommands.show(api.get("/api/v1/os"), json) { |body| MediaCommands.systems(body) }
          end
        end
      end
    end
  end
end
