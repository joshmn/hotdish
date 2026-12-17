module Hotdish
  module CLI
    module Commands
      class Upgrade
        def initialize(@options : Args::Upgrade)
        end

        def call : Int32
          CLI::Upgrade.run(@options)
        end
      end
    end
  end
end
