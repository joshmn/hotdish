module Hotdish
  module CLI
    module Commands
      class Repoint
        def initialize(@options : Args::Repoint)
        end

        def call : Int32
          CLI::Repoint.run(@options)
        end
      end
    end
  end
end
