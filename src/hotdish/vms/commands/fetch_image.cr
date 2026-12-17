module Hotdish
  module VMs
    module Commands
      class FetchImage
        def initialize(@host : Host, @image : Image, @refresh : Bool, @actor : Audit::Actor)
        end

        def call : Int64
          image = @image
          host = @host
          kind = @refresh ? "image.refresh" : "image.download"
          label = Images.label_for(image)
          raise ValidationError.new("#{label} is built for #{image.arch}, and #{host.name} is #{Images.arch_for(host)}") unless image.arch == Images.arch_for(host)
          raise ValidationError.new("that image can't be downloaded to a host") if image.iso? || image.source_url.empty?
          unless host.supports?("images")
            Audit.record(kind, @actor, image.name, {"host" => host.name, "error" => host.images_refusal}, Audit::Result::Failed)
            raise Error.new(host.images_refusal)
          end
          details = {"host" => host.name, "label" => label, "url" => image.source_url}
          job_id = Jobs.enqueue(kind, host_id: host.id, actor: @actor, params: {"image" => image.name, "host" => host.name}, subject: Jobs::Subject.image(image.id, label), slots: [host.id]) do |reporter|
            ImageFetchJob.new.run_fetch(host, image, @refresh, @actor, reporter)
          end
          Audit.record(kind, @actor, image.name, details.merge({"job_id" => job_id.to_s}))
          job_id
        end
      end
    end
  end
end
