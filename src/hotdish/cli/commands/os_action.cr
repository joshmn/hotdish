module Hotdish
  module CLI
    module Commands
      class OsAction
        def initialize(@argv : Array(String), @action : String, @done : String)
        end

        def call : Int32
          json = false
          banner = "os #{@action} <id> [--json]"
          parsed = Args.scan(@argv, banner) { |parser| parser.on("--json", "print the raw api response as json") { json = true } }
          id = Args.exactly(parsed, 1, banner).first
          response = ClientCommands.client.post("/api/v1/os/#{URI.encode_path_segment(id)}/#{@action}", {} of String => String)
          ClientCommands.show(response, json) { |body| "#{body["system"]?.try { |system| Rows.cell(system, "label") } || id} #{@done}\n" }
        end
      end
    end
  end
end
