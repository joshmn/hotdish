module Hotdish
  module CLI
    module Commands
      class Export
        def initialize(@options : Args::Export)
        end

        def call : Int32
          passphrase = ExportPassword.new.export_passphrase(@options)
          raise Failure.new("you need to give a passphrase") if passphrase.empty?
          Server.open_controller_database(migrate: false)
          Remote::Export.write(@options.path, passphrase)
          puts "wrote #{@options.path}"
          0
        ensure
          Hotdish.db?.try(&.close)
        end
      end
    end
  end
end
