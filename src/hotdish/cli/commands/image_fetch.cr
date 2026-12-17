module Hotdish
  module CLI
    module Commands
      class ImageFetch
        def initialize(@argv : Array(String), @action : String)
        end

        def call : Int32
          host = nil
          wait = false
          json = false
          banner = "image #{@action} <os> --host name [--wait] [--json]"
          parsed = Args.scan(@argv, banner) do |parser|
            parser.on("--host NAME", "the host that downloads it") { |value| host = value }
            parser.on("--wait", "stay and show progress until the download finishes") { wait = true }
            parser.on("--json", "print the raw api response as json") { json = true }
          end
          os = Args.exactly(parsed, 1, banner).first
          api = ClientCommands.client
          response = api.post("#{ImageOutput.new.host_path(host)}/#{@action}", {"os" => os})
          ClientCommands.job_result(api, response, wait, json, "#{@action == "refresh" ? "refreshing" : "downloading"} #{os} on #{host}")
        end
      end
    end
  end
end
