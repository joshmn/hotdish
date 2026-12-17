module Hotdish
  module VMs
    module Commands
      class AddCustomImage
        def initialize(@input : CustomImages::Input, @actor : Audit::Actor)
        end

        def call : Image
          label = Inputs::CustomImage.new.check_label!(@input.name)
          url = Inputs::CustomImage.new.check_url!(@input.url)
          checksum = Inputs::CustomImage.new.check_checksum!(@input.checksum)
          arch = Inputs::CustomImage.new.check_arch!(@input.arch)
          like = Inputs::CustomImage.new.check_like!(@input.like)
          id = Inputs::CustomImage.new.slug_for(label)
          if Images.find_by_name?(id) || OsProfiles.find?(id)
            raise ValidationError.new("there's already an image called #{id}. Pick another name")
          end
          if CustomImageRepository.new.all.any? { |image| image.label.downcase == label.downcase }
            raise ValidationError.new("there's already an image called #{label}. Pick another name")
          end
          profile = OsProfiles.find?(Systems::LIKES[like]).not_nil!
          osinfo = profile.osinfo_fallback.presence || "linux2022"
          image_id = Hotdish.db.writer.exec(<<-SQL, id, arch, profile.family, profile.version, osinfo, url, Inputs::CustomImage.new.file_for(id, url, checksum), Systems::LIKE_USERS[like], profile.guest_agent_package, label, checksum, like, @actor.name).last_insert_id
            INSERT INTO images (name, arch, family, version, osinfo, source_url, checksum_url, local_path, default_username, guest_agent_package, enabled, custom, label, checksum, behaves_like, created_by, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, '', ?, ?, ?, 1, 1, ?, ?, ?, ?, unixepoch())
            SQL
          Audit.record("image.custom_add", @actor, id, {"label" => label, "url" => url, "checksum" => checksum.partition(':')[0], "arch" => arch, "behaves_like" => like})
          Images.find?(image_id).not_nil!
        rescue error : SQLite3::Exception
          raise ValidationError.new("there's already an image with that name. Pick another one") if VMs.unique_violation?(error)
          raise error
        end
      end
    end
  end
end
