require "./commands/make_bridge"
require "./commands/serve"
require "./commands/admin"
require "./commands/enroll"
require "./commands/repoint"
require "./commands/export"
require "./commands/import"
require "./commands/setting"
require "./commands/upgrade"
require "./reset"
require "./export_password"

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
        Commands::MakeBridge.new(options).call
      end

      def self.serve(options : Args::Serve) : Int32
        Commands::Serve.new(options).call
      end

      def self.admin(options : Args::Admin) : Int32
        Commands::Admin.new(options).call
      end

      def self.reset_two_factor(username : String, actor : Audit::Actor) : Int32
        Reset.new.reset_two_factor(username, actor)
      end

      def self.reset_backup_key(yes : Bool, actor : Audit::Actor) : Int32
        Reset.new.reset_backup_key(yes, actor)
      end

      def self.enroll(options : Args::Enroll) : Int32
        Commands::Enroll.new(options).call
      end

      def self.repoint(options : Args::Repoint) : Int32
        Commands::Repoint.new(options).call
      end

      def self.export(options : Args::Export) : Int32
        Commands::Export.new(options).call
      end

      def self.export_passphrase(options : Args::Export) : String
        ExportPassword.new.export_passphrase(options)
      end

      def self.import(options : Args::Import) : Int32
        Commands::Import.new(options).call
      end

      def self.setting(options : Args::Setting) : Int32
        Commands::Setting.new(options).call
      end

      def self.doctor : Int32
        config = Config.load
        Server.open_databases_for_doctor(config)
        Doctor.run(config) ? 0 : 1
      end

      def self.upgrade(options : Args::Upgrade) : Int32
        Commands::Upgrade.new(options).call
      end
    end
  end
end
