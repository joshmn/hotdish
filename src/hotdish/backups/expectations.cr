require "./backups"
require "./backup"
require "./manifest"

module Hotdish
  module Backups
    module Expectations
      record Entry, sha256 : String, size_bytes : Int64, virtual_size : Int64, source_bytes : Int64

      @@entries = {} of String => Entry
      @@mutex = Mutex.new

      def self.register(backup : Backup) : Entry
        sha256 = backup.sha256 || raise Error.new("backup #{backup.id} has no recorded checksum, refusing to restore it")
        size = backup.size_bytes || raise Error.new("backup #{backup.id} has no recorded size, refusing to restore it")
        text = backup.manifest || raise Error.new("backup #{backup.id} has no recorded manifest, refusing to restore it")
        manifest = Manifest.parse(text)
        entry = Entry.new(sha256, size, manifest.source_disk_virtual_size, manifest.source_disk_bytes)
        set(backup.object_prefix, entry)
        entry
      end

      def self.set(prefix : String, entry : Entry) : Nil
        @@mutex.synchronize { @@entries[prefix] = entry }
      end

      def self.lookup(prefix : String) : Entry?
        @@mutex.synchronize { @@entries[prefix]? }
      end

      def self.clear : Nil
        @@mutex.synchronize { @@entries.clear }
      end
    end
  end
end
