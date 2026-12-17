module Hotdish
  module VMs
    class ImageRepository
      def all : Array(Image)
        Hotdish.db.reader.query_all("SELECT #{Image::COLUMNS} FROM images ORDER BY name") { |rs| Image.from_rs(rs) }
      end

      def enabled : Array(Image)
        Hotdish.db.reader.query_all("SELECT #{Image::COLUMNS} FROM images WHERE enabled = 1 ORDER BY name") { |rs| Image.from_rs(rs) }
      end

      def find?(id : Int64) : Image?
        Hotdish.db.reader.query_one?("SELECT #{Image::COLUMNS} FROM images WHERE id = ?", id) { |rs| Image.from_rs(rs) }
      end

      def find_by_name?(name : String) : Image?
        Hotdish.db.reader.query_one?("SELECT #{Image::COLUMNS} FROM images WHERE name = ?", name) { |rs| Image.from_rs(rs) }
      end

      def default_for(arch : String) : Image?
        candidates = enabled.select { |image| image.arch == arch }
        preferred = OsProfiles.id_for_image(Settings.string("vm.image"))
        candidates.find { |image| OsProfiles.id_for_image(image.name) == preferred } ||
          candidates.find { |image| OsProfiles.id_for_image(image.name) == OsProfiles::DEFAULT_ID } ||
          candidates.first?
      end

      def for_os?(os_id : String, arch : String) : Image?
        enabled.find { |image| image.arch == arch && OsProfiles.id_for_image(image.name) == os_id }
      end

      def for_os_any?(os_id : String, arch : String) : Image?
        all.find { |image| !image.iso? && image.arch == arch && OsProfiles.id_for_image(image.name) == os_id }
      end

      def refreshable : Array(Image)
        all.reject { |image| image.custom? || image.iso? }
      end

      def custom : Array(Image)
        Hotdish.db.reader.query_all("SELECT #{Image::COLUMNS} FROM images WHERE custom = 1 ORDER BY label, name") { |rs| Image.from_rs(rs) }
      end

      def available(arch : String? = nil) : Array(OsProfiles::Profile)
        images = enabled
        OsProfiles.all.select do |profile|
          images.any? { |image| OsProfiles.id_for_image(image.name) == profile.id && (arch.nil? || image.arch == arch) }
        end
      end
    end
  end
end
