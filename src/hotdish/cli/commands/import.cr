module Hotdish
  module CLI
    module Commands
      class Import
        def initialize(@options : Args::Import)
        end

        def call : Int32
          raise Failure.new("#{Paths.database} already exists, pass --force to overwrite it") if File.exists?(Paths.database) && !@options.force
          passphrase = @options.passphrase_stdin ? Prompt.stdin_line : (ENV["HOTDISH_PASSPHRASE"]? || Prompt.secret("passphrase: "))
          raise Failure.new("you need to give a passphrase") if passphrase.empty?
          Server.make_directories(Role::Controller)
          kit = @options.recovery_kit
          path = @options.path
          if @options.from_s3 && kit
            Importer.from_s3(kit, passphrase)
          elsif path
            Importer.from_export(path, passphrase)
          else
            raise UsageError.new("say what to import: a file, or --from-s3 with --recovery-kit")
          end
          puts "imported, start the service and the panel comes up"
          0
        end
      end
    end
  end
end
