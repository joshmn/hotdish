module Hotdish
  module CLI
    module Commands
      class Setting
        def initialize(@options : Args::Setting)
        end

        def call : Int32
          unless Settings.known?(@options.key)
            suggestion = Settings.closest(@options.key).try { |key| ", did you mean #{key}?" }
            raise Failure.new("there's no setting called #{@options.key}#{suggestion}")
          end
          Server.open_controller_database
          if Settings.secret?(@options.key)
            if @options.value
              raise Failure.new("#{@options.key} is a secret, and anything typed on the command line lands in your shell history. leave the value off and hotdish will ask, or pipe it in: hotdish setting set #{@options.key} < file")
            end
            value = Prompt.secret("#{@options.key}: ").strip
            raise Failure.new("that was empty, nothing was changed") if value.empty?
            SecretBox.generate_key(Paths.secret_key)
            Hotdish.secret_box = SecretBox.load
            Settings.set_secret(@options.key, value)
          else
            Settings.set(@options.key, @options.value || Prompt.line("#{@options.key}: ").strip)
            Backups::Store.defaults_changed([@options.key])
          end
          Audit.record("setting.change", Audit::Actor.new("cli"), target: @options.key)
          puts "set #{@options.key}"
          0
        ensure
          Hotdish.db?.try(&.close)
        end
      end
    end
  end
end
