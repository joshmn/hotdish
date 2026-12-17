module Hotdish
  module VMs
    module Commands
      class UpdateCustomImage
        def initialize(@image : Image, @input : CustomImages::Input, @actor : Audit::Actor)
        end

        def call : Image
          image = @image
          raise ValidationError.new("only images you added can be changed") unless image.custom?
          label = @input.name.nil? ? image.label : Inputs::CustomImage.new.check_label!(@input.name)
          url = @input.url.nil? ? image.source_url : Inputs::CustomImage.new.check_url!(@input.url)
          checksum = @input.checksum.nil? ? image.checksum : Inputs::CustomImage.new.check_checksum!(@input.checksum)
          if @input.arch.try { |arch| Inputs::CustomImage.new.check_arch!(arch) != image.arch }
            raise ValidationError.new("an image's architecture can't change once it's added. Add it again as a new image")
          end
          if @input.like.try { |like| Inputs::CustomImage.new.check_like!(like) != image.behaves_like }
            raise ValidationError.new("an image's family can't change once it's added, since VMs made from it already use its settings. Add it again as a new image")
          end
          if label.downcase != image.label.downcase && CustomImageRepository.new.all.any? { |other| other.id != image.id && other.label.downcase == label.downcase }
            raise ValidationError.new("there's already an image called #{label}. Pick another name")
          end
          changed = [] of String
          changed << "name" if label != image.label
          changed << "url" if url != image.source_url
          changed << "checksum" if checksum != image.checksum
          return image if changed.empty?
          local_path = Inputs::CustomImage.new.file_for(image.name, url, checksum)
          Hotdish.db.writer.exec("UPDATE images SET label = ?, source_url = ?, checksum = ?, local_path = ?, updated_at = unixepoch() WHERE id = ?", label, url, checksum, local_path, image.id)
          details = {"label" => label, "changed" => changed.join(", "), "downloads_again" => (local_path != image.local_path ? "yes" : "no")}
          details["url"] = url if changed.includes?("url")
          Audit.record("image.custom_edit", @actor, image.name, details)
          Images.find?(image.id).not_nil!
        end
      end
    end
  end
end
