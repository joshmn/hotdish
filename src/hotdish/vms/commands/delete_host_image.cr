module Hotdish
  module VMs
    module Commands
      class DeleteHostImage
        def initialize(@host : Host, @file : String, @actor : Audit::Actor)
        end

        def call : Nil
          file = @file
          host = @host
          name = file.strip
          raise ValidationError.new("give the name of the image file to delete") if name.empty?
          unless host.supports?("images")
            Audit.record("image.delete", @actor, name, {"host" => host.name, "error" => host.images_refusal}, Audit::Result::Failed)
            raise Error.new(host.images_refusal)
          end
          arch = Images.arch_for(host)
          image = Images.all.find { |entry| !entry.iso? && entry.arch == arch && entry.file_name == name }
          details = {"host" => host.name}
          if image
            details["image"] = image.name
            vms = Repo.for_host(host.id)
            used = vms.select { |vm| vm.image_id == image.id }.map(&.name).sort
            rescue_for = Queries::HostImageList.new.rescue_users(host, image, vms)
            unless used.empty? && rescue_for.empty?
              message = ImageUsage.new.refusal(host, Images.label_for(image), used, rescue_for)
              Audit.record("image.delete", @actor, name, details.merge({"error" => message}), Audit::Result::Failed)
              raise ImageInUseError.new(message)
            end
          end
          begin
            host.delete_image(name)
          rescue error : Host::Error
            Audit.record("image.delete", @actor, name, details.merge({"error" => error.message.to_s}), Audit::Result::Failed)
            raise error
          end
          Audit.record("image.delete", @actor, name, details)
          Events.publish("images:#{host.id}", "changed", {file: name})
        end
      end
    end
  end
end
