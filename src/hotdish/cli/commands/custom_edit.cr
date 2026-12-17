module Hotdish
  module CLI
    module Commands
      class CustomEdit
        def initialize(@argv : Array(String))
        end

        def call : Int32
          name = nil
          url = nil
          checksum = nil
          json = false
          banner = "image custom edit <id> [--name text] [--url https-url] [--checksum hex] [--json]"
          parsed = Args.scan(@argv, banner) do |parser|
            parser.on("--name TEXT", "new name") { |value| name = value }
            parser.on("--url URL", "new https download link") { |value| url = value }
            parser.on("--checksum HEX", "new sha256 or sha512 checksum") { |value| checksum = value }
            parser.on("--json", "print the raw api response as json") { json = true }
          end
          id = Args.exactly(parsed, 1, banner).first
          body = {} of String => String
          name.try { |value| body["name"] = value }
          url.try { |value| body["url"] = value }
          checksum.try { |value| body["checksum"] = value }
          raise UsageError.new("give at least one of --name, --url or --checksum to change") if body.empty?
          response = ClientCommands.client.post("/api/v1/images/custom/#{URI.encode_path_segment(id)}", body)
          ClientCommands.show(response, json) { |done| "saved #{Rows.cell(done["image"], "name")}\n" }
        end
      end
    end
  end
end
