require "./commands/iso_list"
require "./commands/iso_add"
require "./commands/iso_virtio"
require "./commands/iso_upload"
require "./commands/iso_delete"
require "./commands/vm_create_iso"
require "./commands/vm_eject"
require "./media_output"
require "./upload_piece"

require "digest/sha256"
require "uri"
require "./args"
require "./client_commands"
require "./rows"
require "./table"
require "./prompt"

module Hotdish
  module CLI
    module MediaCommands
      ISO_USAGE = "usage: hotdish iso list|add|virtio|upload|delete"

      def self.systems(json : JSON::Any) : String
        MediaOutput.new.systems(json)
      end

      def self.iso(rest : Array(String)) : Int32
        sub = rest.first?
        args = rest[1..]? || [] of String
        case sub
        when "list"   then Commands::IsoList.new(args).call
        when "add"    then Commands::IsoAdd.new(args).call
        when "virtio" then Commands::IsoVirtio.new(args).call
        when "upload" then Commands::IsoUpload.new(args).call
        when "delete" then Commands::IsoDelete.new(args).call
        else
          raise UsageError.new(ISO_USAGE)
        end
      end

      def self.isos(json : JSON::Any) : String
        MediaOutput.new.isos(json)
      end

      def self.iso_list(argv : Array(String)) : Int32
        Commands::IsoList.new(argv).call
      end

      def self.iso_add(argv : Array(String)) : Int32
        Commands::IsoAdd.new(argv).call
      end

      def self.iso_virtio(argv : Array(String)) : Int32
        Commands::IsoVirtio.new(argv).call
      end

      def self.iso_upload(argv : Array(String)) : Int32
        Commands::IsoUpload.new(argv).call
      end

      def self.iso_delete(argv : Array(String)) : Int32
        Commands::IsoDelete.new(argv).call
      end

      def self.vm_create_iso(options : Args::VMCreate) : Int32
        Commands::VmCreateIso.new(options).call
      end

      def self.vm_eject(argv : Array(String)) : Int32
        Commands::VmEject.new(argv).call
      end
    end
  end
end
