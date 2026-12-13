require "digest/sha1"
require "file_utils"
require "json"
require "system/group"
require "./backups"
require "./nbd_client"
require "./qcow2_stream"

module Hotdish
  module Backups
    module DiskExport
      GROUP         = "kvm"
      FOLDER_PREFIX = "nbd-"
      MAP_TIMEOUT   = 30.minutes

      def self.folder(vm : String) : String
        File.join(Paths.scratch, "#{FOLDER_PREFIX}#{Digest::SHA1.hexdigest(vm)[0, 12]}")
      end

      def self.prepare(vm : String) : String
        path = folder(vm)
        FileUtils.rm_rf(path)
        Dir.mkdir(path, 0o700)
        System::Group.find_by?(name: GROUP).try { |group| File.chown(path, gid: group.id.to_i) }
        File.chmod(path, 0o770)
        File.join(path, "s")
      rescue ex : File::Error
        raise Error.new("couldn't make a folder for the disk export: #{ex.message}")
      end

      def self.remove(vm : String) : Nil
        FileUtils.rm_rf(folder(vm))
      rescue File::Error
      end

      def self.extents(socket : String, name : String, changes_only : Bool) : Array(Qcow2Stream::Extent)
        content = map(socket, name).map do |entry|
          zero = entry["zero"].as_bool && !entry["data"].as_bool
          Qcow2Stream::Extent.new(entry["start"].as_i64, entry["length"].as_i64, zero ? Qcow2Stream::Kind::Zero : Qcow2Stream::Kind::Data)
        end
        return content unless changes_only
        changed = map(socket, name, "qemu:dirty-bitmap:backup-#{name}").compact_map do |entry|
          {entry["start"].as_i64, entry["start"].as_i64 + entry["length"].as_i64} unless entry["data"].as_bool
        end
        overlap(content, changed)
      rescue ex : JSON::ParseException | KeyError | TypeCastError
        raise Error.new("couldn't read which blocks of #{name} to back up: #{ex.message}")
      end

      def self.overlap(content : Array(Qcow2Stream::Extent), changed : Array({Int64, Int64})) : Array(Qcow2Stream::Extent)
        result = [] of Qcow2Stream::Extent
        index = 0
        changed.each do |(from, to)|
          while (extent = content[index]?) && extent.finish <= from
            index += 1
          end
          cursor = index
          while (extent = content[cursor]?) && extent.start < to
            start = {extent.start, from}.max
            result << Qcow2Stream::Extent.new(start, {extent.finish, to}.min - start, extent.kind)
            cursor += 1
          end
        end
        result
      end

      private def self.map(socket : String, name : String, bitmap : String? = nil) : Array(JSON::Any)
        options = "driver=nbd,export=#{name},server.type=unix,server.path=#{socket}"
        options += ",x-dirty-bitmap=#{bitmap}" if bitmap
        JSON.parse(Shell.run!(Tools.qemu_img, ["map", "--output=json", "--image-opts", options], timeout: MAP_TIMEOUT).stdout).as_a
      end
    end
  end
end
