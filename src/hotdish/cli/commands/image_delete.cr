module Hotdish
  module CLI
    module Commands
      class ImageDelete
        def initialize(@argv : Array(String))
        end

        def call : Int32
          host = nil
          yes = false
          json = false
          banner = "image delete <file> --host name [--yes] [--json]"
          parsed = Args.scan(@argv, banner) do |parser|
            parser.on("--host NAME", "the host that keeps it") { |value| host = value }
            parser.on("--yes", "skip typing the name to confirm") { yes = true }
            parser.on("--json", "print the raw api response as json") { json = true }
          end
          file = Args.exactly(parsed, 1, banner).first
          path = ImageOutput.new.host_path(host)
          unless yes
            raise Failure.new("there's no terminal to ask on, so deleting needs --yes") unless STDIN.tty?
            typed = Prompt.line("type #{file} to delete it from #{host}: ")
            raise Failure.new("that isn't the file name, nothing was deleted") unless typed.strip == file
          end
          response = ClientCommands.client.post("#{path}/delete", {"file" => file})
          ClientCommands.show(response, json) { |_body| "deleted #{file} from #{host}\n" }
        end
      end
    end
  end
end
