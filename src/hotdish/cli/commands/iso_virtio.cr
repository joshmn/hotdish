module Hotdish
  module CLI
    module Commands
      class IsoVirtio
        def initialize(@argv : Array(String))
        end

        def call : Int32
          host = nil
          wait = false
          json = false
          banner = "iso virtio --host name [--wait] [--json]"
          parsed = Args.scan(@argv, banner) do |parser|
            parser.on("--host NAME", "host that downloads the ISO and keeps it") { |value| host = value }
            parser.on("--wait", "stay and show progress until the download finishes") { wait = true }
            parser.on("--json", "print the raw api response as json") { json = true }
          end
          Args.exactly(parsed, 0, banner)
          target = host.to_s.presence || raise UsageError.new("say which host keeps the ISO with --host")
          api = ClientCommands.client
          ClientCommands.job_result(api, api.post("/api/v1/hosts/#{URI.encode_path_segment(target)}/isos/virtio", {} of String => String), wait, json, "downloading virtio-win.iso")
        end
      end
    end
  end
end
