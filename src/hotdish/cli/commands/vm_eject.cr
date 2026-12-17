module Hotdish
  module CLI
    module Commands
      class VmEject
        def initialize(@argv : Array(String))
        end

        def call : Int32
          json = false
          banner = "vm eject <name> [--json]"
          parsed = Args.scan(@argv, banner) { |parser| parser.on("--json", "print the raw api response as json") { json = true } }
          name = Args.vm_name!(Args.exactly(parsed, 1, banner).first)
          response = ClientCommands.client.post("/api/v1/vms/#{name}/eject-iso", {} of String => String)
          ClientCommands.show(response, json) do |body|
            ejected = body["ejected"]?.try(&.as_a?).try(&.map { |path| File.basename(path.as_s) }) || [] of String
            ejected.empty? ? "the cd drive on #{name} was already empty, so it boots from its disk\n" : "ejected #{ejected.join(" and ")} from #{name}, so it boots from its disk now\n"
          end
        end
      end
    end
  end
end
