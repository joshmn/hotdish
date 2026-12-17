module Hotdish
  module CLI
    module Commands
      class VmSsh
        def initialize(@options : Args::VMSession)
        end

        def call : Int32
          TerminalSession.run(ClientCommands.client, @options.name, "ssh")
        end
      end
    end
  end
end
