module Hotdish
  module CLI
    module Commands
      class VmConsole
        def initialize(@options : Args::VMSession)
        end

        def call : Int32
          TerminalSession.run(ClientCommands.client, @options.name, "serial")
        end
      end
    end
  end
end
