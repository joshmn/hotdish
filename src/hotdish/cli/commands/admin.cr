module Hotdish
  module CLI
    module Commands
      class Admin
        def initialize(@options : Args::Admin)
        end

        def call : Int32
          if @options.action == "reset-backup-key"
            raise Failure.new("hotdish: there's no panel database on this machine, run this on the panel's machine") unless File.exists?(Paths.database)
          end
          Server.open_controller_database
          actor = Audit::Actor.new("cli")
          return Reset.new.reset_two_factor(@options.username, actor) if @options.action == "reset-2fa"
          return Reset.new.reset_backup_key(@options.yes, actor) if @options.action == "reset-backup-key"
          password = @options.password_stdin ? Prompt.stdin_line : Prompt.confirmed_secret("password: ")
          if @options.action == "create"
            Auth.create_user(@options.username, password)
            Audit.record("user.create", actor, target: @options.username)
            puts "created #{@options.username}, who sets up two factor at first sign-in"
          else
            Auth.set_password(@options.username, password)
            Audit.record("user.password_change", actor, target: @options.username)
            puts "changed the password for #{@options.username} and signed out their sessions"
          end
          0
        ensure
          Hotdish.db?.try(&.close)
        end
      end
    end
  end
end
