require "./image_refresher"
require "./image_repository"
require "./image_profile"
require "json"
require "../os_profiles"
require "./errors"

module Hotdish
  module VMs
    record Image,
      id : Int64,
      name : String,
      arch : String,
      family : String,
      version : String,
      osinfo : String,
      source_url : String,
      checksum_url : String,
      local_path : String,
      sha256 : String?,
      default_username : String,
      guest_agent_package : String,
      enabled : Bool,
      refreshed_at : Int64?,
      created_at : Int64,
      custom : Bool = false,
      label : String = "",
      checksum : String = "",
      behaves_like : String = "",
      created_by : String = "",
      updated_at : Int64? = nil do
      include JSON::Serializable

      COLUMNS = "id, name, arch, family, version, osinfo, source_url, checksum_url, local_path, sha256, default_username, guest_agent_package, enabled, refreshed_at, created_at, custom, label, checksum, behaves_like, created_by, updated_at"

      def self.from_rs(rs : DB::ResultSet) : Image
        new(rs.read(Int64), rs.read(String), rs.read(String), rs.read(String), rs.read(String), rs.read(String),
          rs.read(String), rs.read(String), rs.read(String), rs.read(String?), rs.read(String), rs.read(String),
          rs.read(Int64) == 1, rs.read(Int64?), rs.read(Int64), rs.read(Int64) == 1, rs.read(String), rs.read(String),
          rs.read(String), rs.read(String), rs.read(Int64?))
      end

      def enabled? : Bool
        @enabled
      end

      def custom? : Bool
        @custom
      end

      def iso? : Bool
        family == "iso"
      end

      def file_name : String
        File.basename(local_path)
      end
    end

    module Images
      def self.all : Array(Image)
        ImageRepository.new.all
      end

      def self.enabled : Array(Image)
        ImageRepository.new.enabled
      end

      def self.find?(id : Int64) : Image?
        ImageRepository.new.find?(id)
      end

      def self.find_by_name?(name : String) : Image?
        ImageRepository.new.find_by_name?(name)
      end

      def self.default_for(arch : String) : Image?
        ImageRepository.new.default_for(arch)
      end

      def self.for_os?(os_id : String, arch : String) : Image?
        ImageRepository.new.for_os?(os_id, arch)
      end

      def self.profile_for(image : Image) : OsProfiles::Profile?
        ImageProfile.new.profile_for(image)
      end

      def self.os_id_for(image : Image) : String
        ImageProfile.new.os_id_for(image)
      end

      def self.label_for(image : Image) : String
        ImageProfile.new.label_for(image)
      end

      def self.for_os_any?(os_id : String, arch : String) : Image?
        ImageRepository.new.for_os_any?(os_id, arch)
      end

      def self.refreshable : Array(Image)
        ImageRepository.new.refreshable
      end

      def self.custom : Array(Image)
        ImageRepository.new.custom
      end

      def self.available(arch : String? = nil) : Array(OsProfiles::Profile)
        ImageRepository.new.available(arch)
      end

      def self.arch_for(host : Host) : String
        ImageProfile.new.arch_for(host)
      end

      def self.username_for(image : Image) : String
        ImageProfile.new.username_for(image)
      end

      def self.disk_path(image : Image) : String
        ImageProfile.new.disk_path(image)
      end

      def self.to_spec(image : Image) : HostTypes::ImageSpec
        ImageProfile.new.to_spec(image)
      end
    end
  end
end
