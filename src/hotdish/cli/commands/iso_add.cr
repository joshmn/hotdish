module Hotdish
  module CLI
    module Commands
      class IsoAdd
        def initialize(@argv : Array(String))
        end

        def call : Int32
          host = nil
          name = nil
          checksum = nil
          wait = false
          json = false
          banner = "iso add <https-url> --host name [--name file.iso] [--checksum sha256] [--wait] [--json]"
          parsed = Args.scan(@argv, banner) do |parser|
            parser.on("--host NAME", "host that downloads the ISO and keeps it") { |value| host = value }
            parser.on("--name FILE", "file name to save it under, ending in .iso") { |value| name = value }
            parser.on("--checksum HEX", "sha256 or sha512 checksum from the download page") { |value| checksum = value }
            parser.on("--wait", "stay and show progress until the download finishes") { wait = true }
            parser.on("--json", "print the raw api response as json") { json = true }
          end
          url = Args.exactly(parsed, 1, banner).first
          target = host.to_s.presence || raise UsageError.new("say which host keeps the ISO with --host")
          body = {"url" => url}
          name.try { |value| body["name"] = value }
          checksum.try { |value| body["checksum"] = value }
          api = ClientCommands.client
          ClientCommands.job_result(api, api.post("/api/v1/hosts/#{URI.encode_path_segment(target)}/isos", body), wait, json, "downloading #{name || File.basename(URI.parse(url).path)}")
        end
      end
    end
  end
end
