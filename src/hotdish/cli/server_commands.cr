require "./args"
require "./prompt"
require "./upgrade"
require "./importer"
require "./repoint"
require "../paths"
require "../config"
require "../database"
require "../secret_box"
require "../backups/store"
require "../remote/installer/local_bridge"

module Hotdish
  module CLI
    module ServerCommands
      def self.make_bridge(options : Args::MakeBridge) : Int32
        raise Failure.new("hotdish: run this as root") unless LibC.getuid == 0
        bridge = Remote::Installer::LocalBridge.new
        if options.existing
          found = bridge.existing.first? || raise Failure.new("hotdish: this host has no network bridge yet")
          puts found
          return 0
        end
        puts bridge.run
        0
      rescue error : Remote::Installer::Failure
        raise Failure.new("hotdish: #{error.message}")
      end

      def self.serve(options : Args::Serve) : Int32
        config = Config.load(options.config_path || Paths.config_file)
        options.role.try { |role| config.role = role }
        options.host_driver.try { |driver| config.host_driver = driver }
        Server.start(config)
        0
      end

      def self.admin(options : Args::Admin) : Int32
        if options.action == "reset-backup-key"
          raise Failure.new("hotdish: there's no panel database on this machine, run this on the panel's machine") unless File.exists?(Paths.database)
        end
        Server.open_controller_database
        actor = Audit::Actor.new("cli")
        return reset_two_factor(options.username, actor) if options.action == "reset-2fa"
        return reset_backup_key(options.yes, actor) if options.action == "reset-backup-key"
        password = options.password_stdin ? Prompt.stdin_line : Prompt.confirmed_secret("password: ")
        if options.action == "create"
          Auth.create_user(options.username, password)
          Audit.record("user.create", actor, target: options.username)
          puts "created #{options.username}, who sets up two factor at first sign-in"
        else
          Auth.set_password(options.username, password)
          Audit.record("user.password_change", actor, target: options.username)
          puts "changed the password for #{options.username} and signed out their sessions"
        end
        0
      ensure
        Hotdish.db?.try(&.close)
      end

      def self.reset_two_factor(username : String, actor : Audit::Actor) : Int32
        user = Auth.find_user(username) || raise Failure.new("hotdish: no user named #{username}")
        Auth::TwoFactor.reset(user.id)
        Audit.record("user.totp_reset", actor, target: user.username)
        puts "reset two factor for #{user.username}, their recovery codes are gone and their sessions are signed out"
        puts "they'll set up a new authenticator at their next sign-in"
        0
      end

      def self.reset_backup_key(yes : Bool, actor : Audit::Actor) : Int32
        unless yes
          STDERR.puts "this makes a new backup key. after that the panel can't restore backups made with the current key, and the next backup of every vm is a full copy."
          STDERR.puts "the current key is kept next to the new one, not deleted, so you can put it back."
          raise Failure.new("nothing was changed") unless Prompt.line("type reset to continue: ").strip == "reset"
        end
        retired = Keys.reset_age_key
        Settings.set("backup.age_key_confirmed", "false")
        vm_ids = Hotdish.db.reader.query_all("SELECT id FROM vms", as: Int64)
        vm_ids.each { |id| Backups::Chain.reset(id, "the backup key was reset") }
        Audit.record("backup.key_reset", actor, target: "backup-key")
        puts "made a new backup key, its public key is #{Keys.age_recipient}"
        if retired
          puts "the old key is at #{retired}. keep it for as long as you need to read the old backups, and delete it if it leaked"
        end
        puts "the next backup of #{vm_ids.size} #{vm_ids.size == 1 ? "vm" : "vms"} will be a full copy"
        puts "next, open Backups, then Backup key, download the new private key and make a new recovery kit. old recovery kits still hold the old key"
        0
      end

      def self.enroll(options : Args::Enroll) : Int32
        Server.make_directories(Role::Agent)
        token = options.token
        token = Prompt.stdin_line if options.token_stdin || token.nil?
        result = Remote::Agent.enroll(options.panel, token)
        puts "enrolled as #{result.host_name} (host #{result.host_id}), panel fingerprint #{result.controller_fingerprint}"
        puts "start the service and the host comes online"
        0
      end

      def self.repoint(options : Args::Repoint) : Int32
        Repoint.run(options)
      end

      def self.export(options : Args::Export) : Int32
        passphrase = export_passphrase(options)
        raise Failure.new("you need to give a passphrase") if passphrase.empty?
        Server.open_controller_database(migrate: false)
        Remote::Export.write(options.path, passphrase)
        puts "wrote #{options.path}"
        0
      ensure
        Hotdish.db?.try(&.close)
      end

      def self.export_passphrase(options : Args::Export) : String
        options.passphrase_stdin ? Prompt.stdin_line : (ENV["HOTDISH_PASSPHRASE"]? || Prompt.confirmed_secret("passphrase: "))
      end

      def self.import(options : Args::Import) : Int32
        raise Failure.new("#{Paths.database} already exists, pass --force to overwrite it") if File.exists?(Paths.database) && !options.force
        passphrase = options.passphrase_stdin ? Prompt.stdin_line : (ENV["HOTDISH_PASSPHRASE"]? || Prompt.secret("passphrase: "))
        raise Failure.new("you need to give a passphrase") if passphrase.empty?
        Server.make_directories(Role::Controller)
        kit = options.recovery_kit
        path = options.path
        if options.from_s3 && kit
          Importer.from_s3(kit, passphrase)
        elsif path
          Importer.from_export(path, passphrase)
        else
          raise UsageError.new("say what to import: a file, or --from-s3 with --recovery-kit")
        end
        puts "imported, start the service and the panel comes up"
        0
      end

      def self.setting(options : Args::Setting) : Int32
        unless Settings.known?(options.key)
          suggestion = Settings.closest(options.key).try { |key| ", did you mean #{key}?" }
          raise Failure.new("there's no setting called #{options.key}#{suggestion}")
        end
        Server.open_controller_database
        if Settings.secret?(options.key)
          if options.value
            raise Failure.new("#{options.key} is a secret, and anything typed on the command line lands in your shell history. leave the value off and hotdish will ask, or pipe it in: hotdish setting set #{options.key} < file")
          end
          value = Prompt.secret("#{options.key}: ").strip
          raise Failure.new("that was empty, nothing was changed") if value.empty?
          SecretBox.generate_key(Paths.secret_key)
          Hotdish.secret_box = SecretBox.load
          Settings.set_secret(options.key, value)
        else
          Settings.set(options.key, options.value || Prompt.line("#{options.key}: ").strip)
          Backups::Store.defaults_changed([options.key])
        end
        Audit.record("setting.change", Audit::Actor.new("cli"), target: options.key)
        puts "set #{options.key}"
        0
      ensure
        Hotdish.db?.try(&.close)
      end

      def self.doctor : Int32
        config = Config.load
        Server.open_databases_for_doctor(config)
        Doctor.run(config) ? 0 : 1
      end

      def self.upgrade(options : Args::Upgrade) : Int32
        Upgrade.run(options)
      end
    end
  end
end
