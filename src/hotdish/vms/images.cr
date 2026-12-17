require "json"
require "../os_profiles"
require "./errors"

module Hotdish
  module VMs
    record Image,
      id : Int64,
      name : String,
      arch : String,
      family : String,
      version : String,
      osinfo : String,
      source_url : String,
      checksum_url : String,
      local_path : String,
      sha256 : String?,
      default_username : String,
      guest_agent_package : String,
      enabled : Bool,
      refreshed_at : Int64?,
      created_at : Int64,
      custom : Bool = false,
      label : String = "",
      checksum : String = "",
      behaves_like : String = "",
      created_by : String = "",
      updated_at : Int64? = nil do
      include JSON::Serializable

      COLUMNS = "id, name, arch, family, version, osinfo, source_url, checksum_url, local_path, sha256, default_username, guest_agent_package, enabled, refreshed_at, created_at, custom, label, checksum, behaves_like, created_by, updated_at"

      def self.from_rs(rs : DB::ResultSet) : Image
        new(rs.read(Int64), rs.read(String), rs.read(String), rs.read(String), rs.read(String), rs.read(String),
          rs.read(String), rs.read(String), rs.read(String), rs.read(String?), rs.read(String), rs.read(String),
          rs.read(Int64) == 1, rs.read(Int64?), rs.read(Int64), rs.read(Int64) == 1, rs.read(String), rs.read(String),
          rs.read(String), rs.read(String), rs.read(Int64?))
      end

      def enabled? : Bool
        @enabled
      end

      def custom? : Bool
        @custom
      end

      def iso? : Bool
        family == "iso"
      end

      def file_name : String
        File.basename(local_path)
      end
    end

    module Images
      def self.all : Array(Image)
        Hotdish.db.reader.query_all("SELECT #{Image::COLUMNS} FROM images ORDER BY name") { |rs| Image.from_rs(rs) }
      end

      def self.enabled : Array(Image)
        Hotdish.db.reader.query_all("SELECT #{Image::COLUMNS} FROM images WHERE enabled = 1 ORDER BY name") { |rs| Image.from_rs(rs) }
      end

      def self.find?(id : Int64) : Image?
        Hotdish.db.reader.query_one?("SELECT #{Image::COLUMNS} FROM images WHERE id = ?", id) { |rs| Image.from_rs(rs) }
      end

      def self.find_by_name?(name : String) : Image?
        Hotdish.db.reader.query_one?("SELECT #{Image::COLUMNS} FROM images WHERE name = ?", name) { |rs| Image.from_rs(rs) }
      end

      def self.default_for(arch : String) : Image?
        candidates = enabled.select { |image| image.arch == arch }
        preferred = OsProfiles.id_for_image(Settings.string("vm.image"))
        candidates.find { |image| OsProfiles.id_for_image(image.name) == preferred } ||
          candidates.find { |image| OsProfiles.id_for_image(image.name) == OsProfiles::DEFAULT_ID } ||
          candidates.first?
      end

      def self.for_os?(os_id : String, arch : String) : Image?
        enabled.find { |image| image.arch == arch && OsProfiles.id_for_image(image.name) == os_id }
      end

      def self.profile_for(image : Image) : OsProfiles::Profile?
        OsProfiles.for_image?(image.name) || OsProfiles.for_family?(image.family, image.version)
      end

      def self.os_id_for(image : Image) : String
        return image.name if image.custom?
        profile_for(image).try(&.id) || OsProfiles.id_for_image(image.name)
      end

      def self.label_for(image : Image) : String
        return image.label.presence || image.name if image.custom?
        profile_for(image).try(&.label) || image.name
      end

      def self.for_os_any?(os_id : String, arch : String) : Image?
        all.find { |image| !image.iso? && image.arch == arch && OsProfiles.id_for_image(image.name) == os_id }
      end

      def self.refreshable : Array(Image)
        all.reject { |image| image.custom? || image.iso? }
      end

      def self.custom : Array(Image)
        Hotdish.db.reader.query_all("SELECT #{Image::COLUMNS} FROM images WHERE custom = 1 ORDER BY label, name") { |rs| Image.from_rs(rs) }
      end

      def self.available(arch : String? = nil) : Array(OsProfiles::Profile)
        images = enabled
        OsProfiles.all.select do |profile|
          images.any? { |image| OsProfiles.id_for_image(image.name) == profile.id && (arch.nil? || image.arch == arch) }
        end
      end

      def self.arch_for(host : Host) : String
        host.arch
      end

      def self.username_for(image : Image) : String
        explicit = Settings.stored?("vm.username") ? Settings.string("vm.username").strip.presence : nil
        explicit || image.default_username
      end

      def self.disk_path(image : Image) : String
        return image.local_path if image.local_path.starts_with?('/')
        File.join(Paths.images, image.local_path.lchop("images/"))
      end

      def self.to_spec(image : Image) : HostTypes::ImageSpec
        profile = profile_for(image)
        HostTypes::ImageSpec.new(
          name: image.name,
          path: disk_path(image),
          osinfo: image.osinfo,
          family: image.family,
          arch: image.arch,
          username: username_for(image),
          guest_agent_package: image.guest_agent_package,
          os_id: profile.try(&.id) || "",
          admin_group: profile.try(&.admin_group) || "sudo",
          guest_agent_service: profile.try(&.guest_agent_service) || "qemu-guest-agent",
          unlock_guest_agent: profile.try(&.unlock_guest_agent) || false,
          network_renderer: profile.try(&.network) || OsProfiles::NETPLAN,
          osinfo_fallback: profile.try(&.osinfo_fallback) || "",
          uefi: profile.try(&.uefi) || false,
          source_url: image.source_url,
          checksum_url: image.checksum_url,
          checksum: image.checksum
        )
      end
    end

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
