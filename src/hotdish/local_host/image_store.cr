require "json"
require "socket"
require "uri"
require "../host/image_types"
require "./image_fetcher"
require "./virsh"
require "./parsers"
require "../paths"
require "../shell"

module Hotdish
  class LocalHost < Host
    class ImageStore
      getter image_fetcher : ImageFetcher = ImageFetcher.new
      @osinfo_ids : Set(String)? = nil
      @image_locks = {} of String => Mutex
      @image_locks_mutex = Mutex.new
      @images_downloading = Set(String).new

      def initialize(@name : String)
      end

      IMAGE_FILE_PATTERN    = /\A[A-Za-z0-9][A-Za-z0-9._+-]{0,199}\z/
      IMAGE_SKIPPED_ENDINGS = {".partial", ".new", ".json"}

      property? image_url_check : Bool = true

      def list_images : Array(HostTypes::ImageFile)
        dir = Paths.images
        return [] of HostTypes::ImageFile unless Dir.exists?(dir)
        files = [] of HostTypes::ImageFile
        Dir.each_child(dir) do |child|
          next unless image_file_name?(child)
          info = File.info?(File.join(dir, child), follow_symlinks: false)
          next unless info && info.file?
          files << image_file(File.join(dir, child), info)
        end
        files.sort_by(&.file)
      rescue error : File::Error
        raise Error.new("couldn't read #{Paths.images}: #{error.message}")
      end

      def fetch_image(image : HostTypes::ImageSpec, reporter : Jobs::Reporter) : HostTypes::ImageFile
        path = checked_image_path(image.path)
        with_image_lock(path) { download_image(image, reporter) }
        info = File.info?(path, follow_symlinks: false) || raise Error.new("the download finished but #{File.basename(path)} isn't on #{@name}")
        image_file(path, info)
      end

      def delete_image(file : String) : Nil
        raise Error.new("#{file} isn't an image file name Hot Dish uses") unless image_file_name?(file)
        path = File.join(Paths.images, file)
        info = File.info?(path, follow_symlinks: false) || raise NotFound.new("there is no image called #{file} on #{@name}")
        raise Error.new("#{file} isn't a regular file, so Hot Dish won't delete it") unless info.file?
        if user = image_user(path)
          raise Error.new("#{user} still uses #{file} as a backing file, so it can't be deleted")
        end
        if @image_locks_mutex.synchronize { @images_downloading.includes?(path) }
          raise Error.new("#{file} is downloading on #{@name} right now, so delete it once that finishes")
        end
        with_image_lock(path) do
          File.delete(path)
          File.delete?(ImageFetcher.manifest_path(path))
        end
      rescue error : File::Error
        raise Error.new("couldn't delete #{file}: #{error.message}")
      end

      def download_image(image : HostTypes::ImageSpec, reporter : Jobs::Reporter) : String
        if image.checksum.presence
          expected = literal_checksum(image)
          image_fetcher.fetch_verified(image, image.source_url, expected, reporter, guard: image_url_guard)
        elsif image.checksum_url.presence
          image_fetcher.fetch(image, image.source_url, image.checksum_url, reporter)
        else
          raise Error.new("#{image.name} has no checksum to check the download against")
        end
      end

      def with_image_lock(path : String, & : -> T) : T forall T
        lock = @image_locks_mutex.synchronize { @image_locks[path] ||= Mutex.new }
        lock.synchronize do
          @image_locks_mutex.synchronize { @images_downloading << path }
          begin
            yield
          ensure
            @image_locks_mutex.synchronize { @images_downloading.delete(path) }
          end
        end
      end

      private def literal_checksum(image : HostTypes::ImageSpec) : Parsers::Checksums::Found
        algorithm, _, hex = image.checksum.partition(':')
        hex = hex.downcase
        valid = (algorithm == "sha256" && hex.matches?(/\A[0-9a-f]{64}\z/)) || (algorithm == "sha512" && hex.matches?(/\A[0-9a-f]{128}\z/))
        raise Error.new("the checksum for #{image.name} isn't a valid sha256 or sha512 (write it as sha256:<hex> or sha512:<hex>)") unless valid
        Parsers::Checksums::Found.new(algorithm, hex)
      end

      private def checked_image_path(path : String) : String
        file = File.basename(path)
        unless File.dirname(path) == Paths.images && image_file_name?(file)
          raise Error.new("#{path} isn't in #{Paths.images}, so Hot Dish won't download an image there")
        end
        path
      end

      private def image_file_name?(name : String) : Bool
        IMAGE_FILE_PATTERN.matches?(name) && !name.includes?("..") && IMAGE_SKIPPED_ENDINGS.none? { |ending| name.ends_with?(ending) }
      end

      private def image_file(path : String, info : File::Info) : HostTypes::ImageFile
        manifest = ImageFetcher.manifest(path)
        HostTypes::ImageFile.new(
          file: File.basename(path),
          size_bytes: info.size.to_i64,
          modified_at: info.modification_time.to_unix,
          sha256: manifest.try(&.sha256),
          sha512: manifest.try(&.sha512),
          source_url: manifest.try(&.source_url.presence),
          published: manifest.try(&.published),
          downloaded_at: manifest.try(&.downloaded_at)
        )
      end

      private def image_user(path : String) : String?
        names = Parsers::DomainList.parse(Virsh.run!(["list", "--all", "--name"], timeout: Virsh::QUICK).stdout)
        names.each do |domain_name|
          result = Virsh.run(["domblklist", domain_name, "--details"], timeout: Virsh::QUICK)
          next unless result.success?
          Parsers::Domblklist.parse(result.stdout).each do |row|
            source = row.source || next
            return domain_name if source == path
            next unless row.device == "disk"
            return domain_name if backing_chain(source).includes?(path)
          end
        end
        nil
      end

      private def backing_chain(disk : String) : Array(String)
        result = Shell.run("qemu-img", ["info", "--force-share", "--backing-chain", "--output=json", disk], timeout: Virsh::QUICK)
        return [] of String unless result.success?
        parsed = JSON.parse(result.stdout)
        layers = parsed.as_a? || [parsed]
        layers.flat_map do |layer|
          ["filename", "backing-filename", "full-backing-filename"].compact_map { |key| layer[key]?.try(&.as_s?) }
        end
      rescue JSON::ParseException | Shell::Error
        [] of String
      end

      private def image_url_guard : Proc(String, Nil)
        ->(url : String) { check_download_url!(url, "Image links", image_url_check?); nil }
      end

      def check_download_url!(url : String, what : String, resolve : Bool) : Nil
        uri = URI.parse(url)
        valid_scheme = uri.scheme == "https" || (!image_fetcher.require_https && uri.scheme == "http")
        raise Error.new("#{what} have to start with https://") unless valid_scheme
        host = uri.host.presence || raise Error.new("#{url} has no hostname in it")
        return unless resolve
        addresses = Socket::Addrinfo.resolve(host, uri.port || 443, type: Socket::Type::STREAM)
        addresses.each do |info|
          ip = info.ip_address
          if ip.loopback? || ip.link_local? || ip.unspecified?
            raise Error.new("#{host} points at #{ip.address}, which is this host or its cloud metadata service. Hot Dish won't download from there")
          end
        end
      rescue error : Socket::Error
        raise Error.new("couldn't look up #{url}: #{error.message}")
      rescue URI::Error
        raise Error.new("#{url} isn't a valid link")
      end

      def ensure_image(image : HostTypes::ImageSpec, reporter : Jobs::Reporter) : Nil
        return if File.exists?(image.path) || image.source_url.empty? || (image.checksum_url.empty? && image.checksum.empty?)
        checked_image_path(image.path)
        with_image_lock(image.path) do
          next if File.exists?(image.path)
          reporter.phase("downloading #{image.name}, the first VM to use it on this host has to wait for this")
          download_image(image, reporter)
        end
      end

      def known_osinfo : Set(String)
        if cached = @osinfo_ids
          return cached
        end
        found = begin
          result = Shell.run("virt-install", ["--osinfo", "list"], timeout: Virsh::QUICK)
          result.success? ? Parsers::OsinfoList.parse(result.stdout) : Set(String).new
        rescue Shell::Error
          Set(String).new
        end
        @osinfo_ids = found unless found.empty?
        found
      end

      def with_known_osinfo(spec : HostTypes::ProvisionSpec, reporter : Jobs::Reporter) : HostTypes::ProvisionSpec
        image = spec.image
        fallback = image.osinfo_fallback
        return spec if fallback.empty?
        known = known_osinfo
        return spec if known.empty? || known.includes?(image.osinfo)
        reporter.log("this host's libvirt doesn't know #{image.osinfo} yet, using #{fallback} instead")
        spec.copy_with(image: image.copy_with(osinfo: fallback))
      end

      def refresh_image(image : HostTypes::ImageSpec, source_url : String, checksum_url : String, reporter : Jobs::Reporter) : String
        checked_image_path(image.path)
        with_image_lock(image.path) { image_fetcher.fetch(image, source_url, checksum_url, reporter) }
      end
    end
  end
end
