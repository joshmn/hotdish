module Hotdish
  module CLI
    module Commands
      class IsoList
        def initialize(@argv : Array(String))
        end

        def call : Int32
          host = nil
          json = false
          banner = "iso list [--host name] [--json]"
          parsed = Args.scan(@argv, banner) do |parser|
            parser.on("--host NAME", "only this host, and look in its ISO folder too") { |value| host = value }
            parser.on("--json", "print the raw api response as json") { json = true }
          end
          Args.exactly(parsed, 0, banner)
          api = ClientCommands.client
          response = host ? api.get("/api/v1/hosts/#{URI.encode_path_segment(host.not_nil!)}/isos") : api.get("/api/v1/isos")
          ClientCommands.show(response, json) { |body| MediaOutput.new.isos(body) }
        end
      end
    end
  end
end
