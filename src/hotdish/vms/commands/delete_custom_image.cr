module Hotdish
  module VMs
    module Commands
      class DeleteCustomImage
        def initialize(@image : Image, @actor : Audit::Actor)
        end

        def call : Nil
          image = @image
          raise ValidationError.new("only images you added can be deleted") unless image.custom?
          label = Images.label_for(image)
          users = CustomImageRepository.new.users(image)
          unless users.empty?
            refuse(image, @actor, "#{HostImages.names(users)} #{users.size == 1 ? "was" : "were"} made from #{label}. Delete or reinstall #{users.size == 1 ? "it" : "them"} with another system first")
          end
          if Systems.default_id == image.name
            refuse(image, @actor, "#{label} is the default for new VMs. Pick another default first")
          end
          if image.enabled? && Systems.offered.none? { |other| other.id != image.name }
            refuse(image, @actor, "#{label} is the only system turned on. Turn another one on first")
          end
          Hotdish.db.writer.exec("DELETE FROM images WHERE id = ?", image.id)
          Audit.record("image.custom_delete", @actor, image.name, {"label" => label, "url" => image.source_url})
          file = image.file_name
          spawn(name: "custom-image-cleanup") { ImageCleanup.new.clean_up(file) }
        end

        private def refuse(image : Image, actor : Audit::Actor, message : String) : NoReturn
          Audit.record("image.custom_delete", actor, image.name, {"error" => message}, Audit::Result::Failed)
          raise ImageInUseError.new(message)
        end
      end
    end
  end
end
