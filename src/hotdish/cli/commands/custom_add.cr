module Hotdish
  module CLI
    module Commands
      class CustomAdd
        def initialize(@argv : Array(String))
        end

        def call : Int32
          checksum = nil
          arch = "amd64"
          like = nil
          json = false
          banner = "image custom add <name> <https-url> --checksum hex --like ubuntu|debian|rhel [--arch amd64|arm64] [--json]"
          parsed = Args.scan(@argv, banner) do |parser|
            parser.on("--checksum HEX", "sha256 or sha512 checksum from the download page") { |value| checksum = value }
            parser.on("--like FAMILY", "which family it behaves like: ubuntu, debian or rhel") { |value| like = value }
            parser.on("--arch ARCH", "amd64 (default) or arm64") { |value| arch = value }
            parser.on("--json", "print the raw api response as json") { json = true }
          end
          name, url = Args.exactly(parsed, 2, banner)
          raise UsageError.new("give the image's checksum with --checksum") unless checksum
          raise UsageError.new("say which family the image behaves like, with --like ubuntu, debian or rhel") unless like
          body = {"name" => name, "url" => url, "checksum" => checksum.to_s, "arch" => arch, "behaves_like" => like.to_s}
          response = ClientCommands.client.post("/api/v1/images/custom", body)
          ClientCommands.show(response, json) { |done| "added #{Rows.cell(done["image"], "name")} with id #{Rows.cell(done["image"], "id")}\n" }
        end
      end
    end
  end
end
