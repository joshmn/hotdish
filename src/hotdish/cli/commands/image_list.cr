module Hotdish
  module CLI
    module Commands
      class ImageList
        def initialize(@argv : Array(String))
        end

        def call : Int32
          host = nil
          json = false
          banner = "image list --host name [--json]"
          parsed = Args.scan(@argv, banner) do |parser|
            parser.on("--host NAME", "the host whose images to list") { |value| host = value }
            parser.on("--json", "print the raw api response as json") { json = true }
          end
          Args.exactly(parsed, 0, banner)
          ClientCommands.show(ClientCommands.client.get(ImageOutput.new.host_path(host)), json) { |body| ImageOutput.new.images(body) }
        end
      end
    end
  end
end
