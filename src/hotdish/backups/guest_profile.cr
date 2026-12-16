module Hotdish
  module Backups
    class GuestProfile
      def osinfo(image_id : Int64) : String
        Hotdish.db.reader.query_one?("SELECT osinfo FROM images WHERE id = ?", image_id, as: String) || "generic"
      end

      def guest_network_for(image_id : Int64) : String
        row = Hotdish.db.reader.query_one?("SELECT name, family, version FROM images WHERE id = ?", image_id, as: {String, String, String})
        return OsProfiles::NETPLAN unless row
        name, family, version = row
        return "none" if Service::ISO_IMAGE_NAMES.includes?(name)
        profile = OsProfiles.for_image?(name) || OsProfiles.for_family?(family, version)
        profile && profile.network_manager? ? OsProfiles::NETWORK_MANAGER : OsProfiles::NETPLAN
      end

      def expects_agent?(vm_id : Int64?, image_id : Int64) : Bool
        name = Hotdish.db.reader.query_one?("SELECT name FROM images WHERE id = ?", image_id, as: String) || ""
        return true unless Service::ISO_IMAGE_NAMES.includes?(name)
        return false unless vm_id
        Hotdish.db.reader.query_one?("SELECT agent_seen_at IS NOT NULL FROM vm_iso_installs WHERE vm_id = ?", vm_id, as: Bool) || false
      end

      def restore_osinfo(source : VMs::VM?, manifest : Manifest, image_id : Int64) : String
        if from = source
          installed = Hotdish.db.reader.query_one?("SELECT osinfo FROM vm_iso_installs WHERE vm_id = ?", from.id, as: String)
          return installed if installed
          return osinfo(image_id)
        end
        manifest.extra["osinfo"]?.try(&.presence) || osinfo(image_id)
      end
    end
  end
end
