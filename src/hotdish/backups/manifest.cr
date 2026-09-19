require "json"
require "./backups"
require "./naming"

module Hotdish
  module Backups
    struct Manifest
      include JSON::Serializable

      record DiskEntry,
        name : String,
        target : String,
        object : String,
        size_bytes : Int64,
        sha256 : String,
        virtual_size : Int64,
        source_bytes : Int64 do
        include JSON::Serializable
      end

      getter version : Int32
      getter hotdish_version : String
      getter vm_name : String
      getter created_at : String
      getter ip : String?
      getter image : String?
      getter script : String?
      getter disk_object : String
      getter size_bytes : Int64
      getter sha256 : String
      getter source_disk_virtual_size : Int64
      getter source_disk_bytes : Int64
      getter compression : String
      getter encryption : String
      getter age_recipient : String
      getter extra : Hash(String, String) = {} of String => String
      getter incremental : Bool = false
      getter checkpoint : String? = nil
      getter parent : String? = nil
      getter parent_checkpoint : String? = nil
      getter chain : Array(HostTypes::ChainPiece) = [] of HostTypes::ChainPiece
      getter disks : Array(DiskEntry) = [] of DiskEntry

      def initialize(@version, @hotdish_version, @vm_name, @created_at, @ip, @image, @script, @disk_object, @size_bytes, @sha256, @source_disk_virtual_size, @source_disk_bytes, @compression, @encryption, @age_recipient, @extra, @incremental = false, @checkpoint = nil, @parent = nil, @parent_checkpoint = nil, @chain = [] of HostTypes::ChainPiece, @disks = [] of DiskEntry)
      end

      def self.build(request : HostTypes::BackupRequest, upload : S3::Upload, virtual_size : Int64, source_bytes : Int64, created_at : Time, inferred : Hash(String, String) = {} of String => String, checkpoint : String? = nil, parent : HostTypes::ChainParent? = nil, disks : Array(DiskEntry) = [] of DiskEntry) : Manifest
        extra = inferred.merge(request.manifest_extra)
        ip = extra.delete("ip")
        image = extra.delete("image")
        script = extra.delete("script")
        version = parent ? 2 : 1
        new(version, Hotdish::VERSION, request.vm_name, created_at.to_utc.to_rfc3339, ip, image, script, Naming::DISK_OBJECT, upload.bytes, upload.sha256, virtual_size, source_bytes, "zstd", "age", request.age_recipient, extra,
          !parent.nil?, checkpoint, parent.try(&.object_prefix), parent.try(&.checkpoint), parent.try(&.pieces) || [] of HostTypes::ChainPiece, disks)
      end

      def chain_ok?(own_prefix : String) : Bool
        return chain.empty? && parent.nil? && parent_checkpoint.nil? if full?
        last = chain.last? || return false
        return false if parent_checkpoint.nil? || last.object_prefix != parent
        prefixes = chain.map(&.object_prefix)
        return false unless prefixes.uniq.size == prefixes.size && !prefixes.includes?(own_prefix)
        chain.all? { |link| Naming.valid_prefix?(link.object_prefix) && link.size_bytes > 0 && link.sha256.matches?(/\A[0-9a-f]{64}\z/) }
      end

      def full? : Bool
        !incremental
      end

      def piece(prefix : String) : HostTypes::ChainPiece
        extra = disks.map { |entry| HostTypes::ChainDisk.new(entry.name, entry.sha256, entry.size_bytes, entry.virtual_size, entry.source_bytes) }
        HostTypes::ChainPiece.new(prefix, sha256, size_bytes, source_disk_virtual_size, source_disk_bytes, extra)
      end

      def self.parse(text : String) : Manifest
        from_json(text)
      rescue ex : JSON::ParseException | JSON::SerializableError
        raise Error.new("couldn't read the manifest: #{ex.message}")
      end

      def created_time : Time?
        Time.parse_rfc3339(created_at)
      rescue Time::Format::Error
        nil
      end

      def to_text : String
        to_pretty_json
      end
    end
  end
end
