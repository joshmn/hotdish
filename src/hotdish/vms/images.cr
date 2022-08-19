require "json"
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
      created_at : Int64 do
      include JSON::Serializable

      COLUMNS = "id, name, arch, family, version, osinfo, source_url, checksum_url, local_path, sha256, default_username, guest_agent_package, enabled, refreshed_at, created_at"

      def self.from_rs(rs : DB::ResultSet) : Image
        new(rs.read(Int64), rs.read(String), rs.read(String), rs.read(String), rs.read(String), rs.read(String),
          rs.read(String), rs.read(String), rs.read(String), rs.read(String?), rs.read(String), rs.read(String),
          rs.read(Int64) == 1, rs.read(Int64?), rs.read(Int64))
      end

      def enabled? : Bool
        @enabled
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
        preferred = Settings.string("vm.image")
        candidates.find { |image| image.name == preferred } || candidates.first?
      end

      def self.arch_for(host : Host) : String
        Settings.get("host.#{host.id}.arch").presence || local_arch
      end

      def self.local_arch : String
        {% if flag?(:aarch64) %}
          "arm64"
        {% else %}
          "amd64"
        {% end %}
      end

      def self.username_for(image : Image) : String
        explicit = Hotdish.db.reader.query_one?("SELECT value FROM settings WHERE key = 'vm.username'", as: String)
        explicit.try(&.strip.presence) || image.default_username
      end

      def self.disk_path(image : Image) : String
        return image.local_path if image.local_path.starts_with?('/')
        File.join(Paths.images, image.local_path.lchop("images/"))
      end

      def self.to_spec(image : Image) : HostTypes::ImageSpec
        HostTypes::ImageSpec.new(
          name: image.name,
          path: disk_path(image),
          osinfo: image.osinfo,
          family: image.family,
          arch: image.arch,
          username: username_for(image),
          guest_agent_package: image.guest_agent_package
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
        now.day_of_week.value % 7 == Settings.int("images.refresh_weekday") && now.hour == Settings.int("images.refresh_hour")
      end

      def self.reset! : Nil
        @@last_run_on = ""
      end

      def self.refresh_all(actor : Audit::Actor) : Array(Int64)
        hosts = Hosts.all.sort_by(&.id)
        job_ids = [] of Int64
        Images.enabled.each do |image|
          hosts.each do |host|
            next unless Images.arch_for(host) == image.arch
            job_ids << enqueue(image, host, actor)
          end
        end
        job_ids
      end

      def self.enqueue(image : Image, host : Host, actor : Audit::Actor) : Int64
        Audit.record("image.refresh", actor, image.name, {"host" => host.name})
        Jobs.enqueue("image.refresh", host_id: host.id, actor: actor.name, params: {"image" => image.name}) do |reporter|
          reporter.phase("refreshing #{image.name}")
          sha256 = host.refresh_image(Images.to_spec(image), image.source_url, image.checksum_url, reporter)
          Hotdish.db.writer.exec("UPDATE images SET sha256 = ?, refreshed_at = CAST(strftime('%s', 'now') AS INTEGER) WHERE id = ?", sha256, image.id)
          reporter.log("#{image.name} is now at #{sha256}")
        end
      end
    end
  end
end
