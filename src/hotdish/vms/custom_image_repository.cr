module Hotdish
  module VMs
    class CustomImageRepository
      def all : Array(Image)
        Images.custom
      end

      def find!(ref : String) : Image
        wanted = ref.strip
        image = if id = wanted.to_i64?
                  Images.find?(id)
                else
                  Images.find_by_name?(wanted) || all.find { |entry| entry.label == wanted }
                end
        raise NotFoundError.new("there's no custom image called #{wanted}") unless image && image.custom?
        image
      end

      def users_by_image : Hash(Int64, Array(String))
        found = {} of Int64 => Array(String)
        Hotdish.db.reader.query_each("SELECT image_id, name FROM vms WHERE image_id IS NOT NULL ORDER BY name") do |rs|
          image_id = rs.read(Int64)
          (found[image_id] ||= [] of String) << rs.read(String)
        end
        found
      end

      def users(image : Image) : Array(String)
        Hotdish.db.reader.query_all("SELECT name FROM vms WHERE image_id = ? ORDER BY name", image.id, as: String)
      end
    end
  end
end
