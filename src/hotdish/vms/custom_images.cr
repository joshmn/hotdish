require "digest/sha256"
require "uri"
require "../os_profiles"
require "../settings"
require "../audit"
require "../hosts"
require "../isos"
require "./errors"
require "./images"
require "./systems"
require "./host_images"

module Hotdish
  module VMs
    module CustomImages
      PREFIX      = "custom-"
      LABEL_LIMIT = 60
      SLUG_LIMIT  = 40
      ARCHES      = {"amd64", "arm64"}

      record Input, name : String?, url : String?, checksum : String?, arch : String? = nil, like : String? = nil

      def self.all : Array(Image)
        Images.custom
      end

      def self.find!(ref : String) : Image
        wanted = ref.strip
        image = if id = wanted.to_i64?
                  Images.find?(id)
                else
                  Images.find_by_name?(wanted) || all.find { |entry| entry.label == wanted }
                end
        raise NotFoundError.new("there's no custom image called #{wanted}") unless image && image.custom?
        image
      end

      def self.slug_for(label : String) : String
        slug = label.downcase.gsub(/[^a-z0-9]+/, "-").strip('-')
        slug = slug[0, SLUG_LIMIT].rstrip('-')
        slug = slug.rchop(OsProfiles::ARM_SUFFIX).rstrip('-')
        raise ValidationError.new("give the image a name with at least one letter or number") if slug.empty?
        "#{PREFIX}#{slug}"
      end

      def self.file_for(id : String, url : String, checksum : String) : String
        "images/#{id}-#{Digest::SHA256.hexdigest("#{url}\n#{checksum}")[0, 12]}.img"
      end

      def self.check_label!(raw : String?) : String
        label = raw.to_s.strip
        raise ValidationError.new("give the image a name") if label.empty?
        raise ValidationError.new("image names can be at most #{LABEL_LIMIT} characters") if label.size > LABEL_LIMIT
        raise ValidationError.new("image names can't contain control characters") if label.each_char.any?(&.control?)
        label
      end

      def self.check_url!(raw : String?) : String
        link = raw.to_s.strip
        raise ValidationError.new("give the https link to the image file") if link.empty?
        uri = begin
          URI.parse(link)
        rescue URI::Error
          raise ValidationError.new("#{link} isn't a valid link")
        end
        raise ValidationError.new("image links have to start with https://") unless uri.scheme == "https" && uri.host.presence
        raise ValidationError.new("image links can't include a user name or password") if uri.user || uri.password
        file = File.basename(uri.path)
        raise ValidationError.new("that link has to point at a file") if file.empty? || file == "/"
        raise ValidationError.new("image links can be at most 2000 characters") if link.size > 2000
        link
      end

      def self.check_checksum!(raw : String?) : String
        raise ValidationError.new("give the SHA-256 or SHA-512 checksum from the download page. Hot Dish checks each download against it") if raw.to_s.strip.empty?
        sha256, sha512 = Isos.parse_checksum(raw)
        sha256 ? "sha256:#{sha256}" : "sha512:#{sha512}"
      end

      def self.check_like!(raw : String?) : String
        like = raw.to_s.strip.downcase
        return like if Systems::LIKES.has_key?(like)
        raise ValidationError.new("pick the family the image behaves like: ubuntu, debian or rhel")
      end

      def self.check_arch!(raw : String?) : String
        arch = raw.to_s.strip.downcase
        arch = "amd64" if arch == "x86_64"
        arch = "arm64" if arch == "aarch64"
        return arch if ARCHES.includes?(arch)
        raise ValidationError.new("pick the image's architecture: amd64 or arm64")
      end

      def self.add(input : Input, actor : Audit::Actor) : Image
        label = check_label!(input.name)
        url = check_url!(input.url)
        checksum = check_checksum!(input.checksum)
        arch = check_arch!(input.arch)
        like = check_like!(input.like)
        id = slug_for(label)
        if Images.find_by_name?(id) || OsProfiles.find?(id)
          raise ValidationError.new("there's already an image called #{id}. Pick another name")
        end
        if all.any? { |image| image.label.downcase == label.downcase }
          raise ValidationError.new("there's already an image called #{label}. Pick another name")
        end
        profile = OsProfiles.find?(Systems::LIKES[like]).not_nil!
        osinfo = profile.osinfo_fallback.presence || "linux2022"
        image_id = Hotdish.db.writer.exec(<<-SQL, id, arch, profile.family, profile.version, osinfo, url, file_for(id, url, checksum), Systems::LIKE_USERS[like], profile.guest_agent_package, label, checksum, like, actor.name).last_insert_id
          INSERT INTO images (name, arch, family, version, osinfo, source_url, checksum_url, local_path, default_username, guest_agent_package, enabled, custom, label, checksum, behaves_like, created_by, updated_at)
          VALUES (?, ?, ?, ?, ?, ?, '', ?, ?, ?, 1, 1, ?, ?, ?, ?, unixepoch())
          SQL
        Audit.record("image.custom_add", actor, id, {"label" => label, "url" => url, "checksum" => checksum.partition(':')[0], "arch" => arch, "behaves_like" => like})
        Images.find?(image_id).not_nil!
      rescue error : SQLite3::Exception
        raise ValidationError.new("there's already an image with that name. Pick another one") if VMs.unique_violation?(error)
        raise error
      end

      def self.update(image : Image, input : Input, actor : Audit::Actor) : Image
        raise ValidationError.new("only images you added can be changed") unless image.custom?
        label = input.name.nil? ? image.label : check_label!(input.name)
        url = input.url.nil? ? image.source_url : check_url!(input.url)
        checksum = input.checksum.nil? ? image.checksum : check_checksum!(input.checksum)
        if input.arch.try { |arch| check_arch!(arch) != image.arch }
          raise ValidationError.new("an image's architecture can't change once it's added. Add it again as a new image")
        end
        if input.like.try { |like| check_like!(like) != image.behaves_like }
          raise ValidationError.new("an image's family can't change once it's added, since VMs made from it already use its settings. Add it again as a new image")
        end
        if label.downcase != image.label.downcase && all.any? { |other| other.id != image.id && other.label.downcase == label.downcase }
          raise ValidationError.new("there's already an image called #{label}. Pick another name")
        end
        changed = [] of String
        changed << "name" if label != image.label
        changed << "url" if url != image.source_url
        changed << "checksum" if checksum != image.checksum
        return image if changed.empty?
        local_path = file_for(image.name, url, checksum)
        Hotdish.db.writer.exec("UPDATE images SET label = ?, source_url = ?, checksum = ?, local_path = ?, updated_at = unixepoch() WHERE id = ?", label, url, checksum, local_path, image.id)
        details = {"label" => label, "changed" => changed.join(", "), "downloads_again" => (local_path != image.local_path ? "yes" : "no")}
        details["url"] = url if changed.includes?("url")
        Audit.record("image.custom_edit", actor, image.name, details)
        Images.find?(image.id).not_nil!
      end

      def self.users_by_image : Hash(Int64, Array(String))
        found = {} of Int64 => Array(String)
        Hotdish.db.reader.query_each("SELECT image_id, name FROM vms WHERE image_id IS NOT NULL ORDER BY name") do |rs|
          image_id = rs.read(Int64)
          (found[image_id] ||= [] of String) << rs.read(String)
        end
        found
      end

      def self.users(image : Image) : Array(String)
        Hotdish.db.reader.query_all("SELECT name FROM vms WHERE image_id = ? ORDER BY name", image.id, as: String)
      end

      def self.delete(image : Image, actor : Audit::Actor) : Nil
        raise ValidationError.new("only images you added can be deleted") unless image.custom?
        label = Images.label_for(image)
        users = users(image)
        unless users.empty?
          refuse(image, actor, "#{HostImages.names(users)} #{users.size == 1 ? "was" : "were"} made from #{label}. Delete or reinstall #{users.size == 1 ? "it" : "them"} with another system first")
        end
        if Systems.default_id == image.name
          refuse(image, actor, "#{label} is the default for new VMs. Pick another default first")
        end
        if image.enabled? && Systems.offered.none? { |other| other.id != image.name }
          refuse(image, actor, "#{label} is the only system turned on. Turn another one on first")
        end
        Hotdish.db.writer.exec("DELETE FROM images WHERE id = ?", image.id)
        Audit.record("image.custom_delete", actor, image.name, {"label" => label, "url" => image.source_url})
        file = image.file_name
        spawn(name: "custom-image-cleanup") { clean_up(file) }
      end

      def self.clean_up(file : String) : Nil
        Hosts.all.each do |host|
          next unless host.online? && host.supports?("images")
          host.delete_image(file)
        rescue error : Host::NotFound
        rescue error : Host::Error
          Log.info { "couldn't delete #{file} from #{host.name}, left it there: #{error.message}" }
        end
      end

      private def self.refuse(image : Image, actor : Audit::Actor, message : String) : NoReturn
        Audit.record("image.custom_delete", actor, image.name, {"error" => message}, Audit::Result::Failed)
        raise ImageInUseError.new(message)
      end
    end
  end
end
