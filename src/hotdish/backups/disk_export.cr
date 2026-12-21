require "file_utils"
require "json"
require "system/group"
require "system/user"
require "./backups"
require "./domain_xml"
require "./virsh"
require "./nbd_client"
require "./qcow2_stream"

module Hotdish
  module Backups
    class DiskExport
      GROUP         = "kvm"
      FOLDER_PREFIX = "nbd-libvirt-"
      MAP_TIMEOUT   = 30.minutes

      def self.folder?(entry : String) : Bool
        entry.matches?(/\Anbd-[0-9a-f]{12}\z/) || (entry.starts_with?(FOLDER_PREFIX) && entry.lchop(FOLDER_PREFIX).matches?(DomainXml::UUID))
      end

      def initialize(domain_xml : String)
        uuid = DomainXml.parse(domain_xml).xpath_node("/domain/uuid").try(&.content.strip)
        raise Virsh::BeginFailed.new("missing or invalid domain UUID") unless uuid && uuid.matches?(DomainXml::UUID)
        @folder = File.join(Paths.scratch, "#{FOLDER_PREFIX}#{uuid.downcase}")
      end

      def socket : String
        File.join(@folder, "s")
      end

      def prepare : Nil
        remove
        Dir.mkdir(@folder, 0o700)
        if qemu = System::User.find_by?(name: "libvirt-qemu")
          owner = File.info(@folder).owner_id
          acl = "u:#{qemu.id}:rwx,d:u:#{owner}:rw-,d:g::---,d:o::---"
          Shell.run!("setfacl", ["-m", acl, @folder], timeout: 10.seconds)
        elsif group = System::Group.find_by?(name: GROUP)
          File.chown(@folder, gid: group.id.to_i)
          File.chmod(@folder, 0o770)
        end
      rescue ex : File::Error | Shell::Error
        raise Virsh::BeginFailed.new("couldn't prepare the disk export socket: #{ex.message}")
      end

      def remove : Nil
        FileUtils.rm_rf(@folder)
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
