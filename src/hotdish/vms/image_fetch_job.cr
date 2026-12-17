module Hotdish
  module VMs
    class ImageFetchJob
      def run_fetch(host : Host, image : Image, refresh : Bool, actor : Audit::Actor, reporter : Jobs::Reporter) : Nil
        label = Images.label_for(image)
        details = {"host" => host.name, "label" => label, "url" => image.source_url}
        reporter.check_cancelled!
        reporter.phase("#{refresh ? "refreshing" : "downloading"} #{label} on #{host.name}")
        file = host.fetch_image(Images.to_spec(image), reporter)
        unless image.custom?
          Hotdish.db.writer.exec("UPDATE images SET sha256 = ?, refreshed_at = unixepoch() WHERE id = ?", file.sha256, image.id) if file.sha256
        end
        Audit.record("image.downloaded", actor, image.name, details.merge({"sha256" => file.sha256 || "", "size_bytes" => file.size_bytes.to_s}))
        CachedImages.note(host.id, image)
      rescue error : Jobs::Cancelled
        raise error
      rescue error
        Audit.record("image.downloaded", actor, image.name, details.merge({"error" => error.message.to_s}), Audit::Result::Failed) if details
        raise error
      ensure
        Events.publish("images:#{host.id}", "changed", {image: image.name})
      end

      def install_waiting : Nil
        {"image.refresh", "image.download"}.each do |kind|
          Jobs::Slots.register(kind) do |job|
            params = Hash(String, String).from_json(job.params)
            name = params["image"]? || raise Error.new("job #{job.id} doesn't say which image to fetch")
            image = Images.all.find { |entry| entry.name == name } || raise Error.new("the image #{name} has been deleted")
            host = Hosts.get?(job.host_id) || raise Error.new("the host for job #{job.id} isn't connected")
            actor = job.audit_actor
            if params.has_key?("host")
              refresh = job.kind == "image.refresh"
              ->(reporter : Jobs::DatabaseReporter) { run_fetch(host, image, refresh, actor, reporter) }
            else
              ->(reporter : Jobs::DatabaseReporter) { ImageRefresher.run(image, host, actor, reporter) }
            end
          end
        end
      end
    end
  end
end
