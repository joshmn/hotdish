require "./commands/os_list"
require "./commands/os_action"
require "./commands/image_list"
require "./commands/image_fetch"
require "./commands/image_delete"
require "./commands/custom_list"
require "./commands/custom_add"
require "./commands/custom_edit"
require "./commands/custom_delete"
require "./image_output"

require "uri"
require "./args"
require "./client_commands"
require "./rows"
require "./table"
require "./prompt"

module Hotdish
  module CLI
    module ImageCommands
      OS_USAGE     = "usage: hotdish os list|enable|disable|default"
      IMAGE_USAGE  = "usage: hotdish image list|download|refresh|delete|custom"
      CUSTOM_USAGE = "usage: hotdish image custom list|add|edit|delete"

      def self.os(rest : Array(String)) : Int32
        sub = rest.first?
        args = rest[1..]? || [] of String
        case sub
        when "list"    then Commands::OsList.new(args).call
        when "enable"  then Commands::OsAction.new(args, "enable", "is on and offered for new vms").call
        when "disable" then Commands::OsAction.new(args, "disable", "is off and hidden from new vms").call
        when "default" then Commands::OsAction.new(args, "default", "is the default for new vms now").call
        else
          raise UsageError.new(OS_USAGE)
        end
      end

      def self.os_list(argv : Array(String)) : Int32
        Commands::OsList.new(argv).call
      end

      def self.all_systems(json : JSON::Any) : String
        ImageOutput.new.all_systems(json)
      end

      def self.os_action(argv : Array(String), action : String, done : String) : Int32
        Commands::OsAction.new(argv, action, done).call
      end

      def self.image(rest : Array(String)) : Int32
        sub = rest.first?
        args = rest[1..]? || [] of String
        case sub
        when "list"     then Commands::ImageList.new(args).call
        when "download" then Commands::ImageFetch.new(args, "download").call
        when "refresh"  then Commands::ImageFetch.new(args, "refresh").call
        when "delete"   then Commands::ImageDelete.new(args).call
        when "custom"   then custom(args)
        else
          raise UsageError.new(IMAGE_USAGE)
        end
      end

      def self.host_path(host : String?) : String
        ImageOutput.new.host_path(host)
      end

      def self.images(json : JSON::Any) : String
        ImageOutput.new.images(json)
      end

      def self.image_list(argv : Array(String)) : Int32
        Commands::ImageList.new(argv).call
      end

      def self.image_fetch(argv : Array(String), action : String) : Int32
        Commands::ImageFetch.new(argv, action).call
      end

      def self.image_delete(argv : Array(String)) : Int32
        Commands::ImageDelete.new(argv).call
      end

      def self.custom(rest : Array(String)) : Int32
        sub = rest.first?
        args = rest[1..]? || [] of String
        case sub
        when "list"   then Commands::CustomList.new(args).call
        when "add"    then Commands::CustomAdd.new(args).call
        when "edit"   then Commands::CustomEdit.new(args).call
        when "delete" then Commands::CustomDelete.new(args).call
        when "-h", "--help"
          raise HelpRequested.new(CUSTOM_USAGE)
        else
          raise UsageError.new(CUSTOM_USAGE)
        end
      end

      def self.custom_rows(json : JSON::Any) : String
        ImageOutput.new.custom_rows(json)
      end

      def self.custom_list(argv : Array(String)) : Int32
        Commands::CustomList.new(argv).call
      end

      def self.custom_add(argv : Array(String)) : Int32
        Commands::CustomAdd.new(argv).call
      end

      def self.custom_edit(argv : Array(String)) : Int32
        Commands::CustomEdit.new(argv).call
      end

      def self.custom_delete(argv : Array(String)) : Int32
        Commands::CustomDelete.new(argv).call
      end
    end
  end
end
