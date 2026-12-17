module Hotdish
  module CLI
    module Commands
      class MakeBridge
        def initialize(@options : Args::MakeBridge)
        end

        def call : Int32
          raise Failure.new("hotdish: run this as root") unless LibC.getuid == 0
          bridge = Remote::Installer::LocalBridge.new
          if @options.existing
            found = bridge.existing.first? || raise Failure.new("hotdish: this host has no network bridge yet")
            puts found
            return 0
          end
          puts bridge.run
          0
        rescue error : Remote::Installer::Failure
          raise Failure.new("hotdish: #{error.message}")
        end
      end
    end
  end
end
