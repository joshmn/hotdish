module Hotdish
  module VMs
    module ImageRefresher
      @@last_run_on = ""

      def self.start : Nil
        Runtime.every(5.minutes, "image-refresher") { tick }
      end

      def self.tick(now : Time = Time.local) : Array(Int64)
        return [] of Int64 unless due?(now)
        @@last_run_on = now.to_s("%Y-%m-%d")
        refresh_all(Audit::Actor.system)
      end

      def self.due?(now : Time) : Bool
        return false if @@last_run_on == now.to_s("%Y-%m-%d")
        return false unless now.day_of_week.value % 7 == Settings.int("images.refresh_weekday") && now.hour == Settings.int("images.refresh_hour")
        !ran_on?(now)
      end

      private def self.ran_on?(day : Time) : Bool
        !Hotdish.db.reader.query_one?(
          "SELECT 1 FROM jobs WHERE kind = 'image.refresh' AND actor = ? AND created_at >= ? AND created_at <= ? LIMIT 1",
          Audit::Actor.system.name, day.at_beginning_of_day.to_unix, day.at_end_of_day.to_unix, as: Int64
        ).nil?
      end

      def self.reset! : Nil
        @@last_run_on = ""
      end

      def self.refresh_all(actor : Audit::Actor) : Array(Int64)
        hosts = Hosts.all.sort_by(&.id)
        job_ids = [] of Int64
        Images.refreshable.each do |image|
          hosts.each do |host|
            next unless Images.arch_for(host) == image.arch
            next unless wanted_on?(image, host)
            job_ids << enqueue(image, host, actor)
          end
        end
        job_ids
      end

      def self.wanted_on?(image : Image, host : Host) : Bool
        return true if Images.default_for(image.arch).try(&.id) == image.id
        !Hotdish.db.reader.query_one?("SELECT 1 FROM vms WHERE host_id = ? AND image_id = ? LIMIT 1", host.id, image.id, as: Int64).nil?
      end

      def self.enqueue(image : Image, host : Host, actor : Audit::Actor) : Int64
        Audit.record("image.refresh", actor, image.name, {"host" => host.name})
        Jobs.enqueue("image.refresh", host_id: host.id, actor: actor, params: {"image" => image.name}, subject: Jobs::Subject.image(image.id, image.name), slots: [host.id]) do |reporter|
          run(image, host, actor, reporter)
        end
      end

      def self.run(image : Image, host : Host, actor : Audit::Actor, reporter : Jobs::Reporter) : Nil
        details = {"host" => host.name, "url" => image.source_url}
        reporter.check_cancelled!
        reporter.phase("refreshing #{image.name}")
        sha256 = host.refresh_image(Images.to_spec(image), image.source_url, image.checksum_url, reporter)
        Hotdish.db.writer.exec("UPDATE images SET sha256 = ?, refreshed_at = unixepoch() WHERE id = ?", sha256, image.id)
        Audit.record("image.downloaded", actor, image.name, details.merge({"sha256" => sha256}))
        CachedImages.note(host.id, image)
        reporter.log("#{image.name} is now at #{sha256}")
      rescue error : Jobs::Cancelled
        raise error
      rescue error
        Audit.record("image.downloaded", actor, image.name, details.merge({"error" => error.message.to_s}), Audit::Result::Failed) if details
        raise error
      ensure
        Events.publish("images:#{host.id}", "changed", {image: image.name})
      end
    end
  end
end
