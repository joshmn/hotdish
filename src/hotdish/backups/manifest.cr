require "json"
require "./backups"
require "./naming"

module Hotdish
  module Backups
    struct Manifest
      include JSON::Serializable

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

      def initialize(@version, @hotdish_version, @vm_name, @created_at, @ip, @image, @script, @disk_object, @size_bytes, @sha256, @source_disk_virtual_size, @source_disk_bytes, @compression, @encryption, @age_recipient, @extra)
      end

      def self.build(request : HostTypes::BackupRequest, upload : S3::Upload, virtual_size : Int64, source_bytes : Int64, created_at : Time, inferred : Hash(String, String) = {} of String => String) : Manifest
        extra = inferred.merge(request.manifest_extra)
        ip = extra.delete("ip")
        image = extra.delete("image")
        script = extra.delete("script")
        new(1, Hotdish::VERSION, request.vm_name, created_at.to_utc.to_rfc3339, ip, image, script, Naming::DISK_OBJECT, upload.bytes, upload.sha256, virtual_size, source_bytes, "zstd", "age", request.age_recipient, extra)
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
