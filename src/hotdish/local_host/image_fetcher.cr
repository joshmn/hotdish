require "digest/sha256"
require "digest/sha512"
require "http/client"
require "uri"
require "../host"
require "../jobs/reporter"
require "./parsers/checksums"

module Hotdish
  class LocalHost < Host
    class ImageFetcher
      MAX_REDIRECTS  = 5
      PROGRESS_EVERY = 1.second

      property connect_timeout : Time::Span = 15.seconds
      property read_timeout : Time::Span = 60.seconds
      property require_https : Bool = true

      def fetch(image : HostTypes::ImageSpec, source_url : String, checksum_url : String, reporter : Jobs::Reporter) : String
        check_scheme(source_url)
        check_scheme(checksum_url)
        file_name = file_name_for(source_url)
        reporter.phase("fetching checksums")
        expected = expected_digest(checksum_url, file_name)
        reporter.check_cancelled!
        fetch_verified(image, source_url, expected, reporter)
      end

      def fetch_verified(image : HostTypes::ImageSpec, source_url : String, expected : Parsers::Checksums::Found, reporter : Jobs::Reporter, guard : Proc(String, Nil)? = nil) : String
        check_scheme(source_url)
        file_name = file_name_for(source_url)
        if current = up_to_date(image.path, expected)
          reporter.log("#{image.name} already matches #{expected.algorithm} #{expected.hex}, nothing to download")
          return current
        end
        Dir.mkdir_p(File.dirname(image.path))
        partial = "#{image.path}.partial"
        begin
          reporter.phase("downloading #{file_name}")
          published : String? = nil
          digests = download(source_url, partial, reporter, expected.algorithm == "sha512", guard: guard, headers: ->(headers : HTTP::Headers) { published = headers["Last-Modified"]?; nil })
          got = digests[expected.algorithm]
          unless got == expected.hex
            raise Host::Error.new("checksum mismatch for #{file_name}: expected #{expected.algorithm} #{expected.hex}, got #{got}")
          end
          actual = digests["sha256"]
          reporter.phase("swapping in #{file_name}")
          File.rename(partial, image.path)
          write_manifest(image.path, HostTypes::ImageManifest.new(actual, digests["sha512"]?, source_url, published, Time.utc.to_unix))
          reporter.log("#{image.name} updated, sha256 #{actual}")
          actual
        ensure
          File.delete?(partial)
        end
      rescue error : File::Error
        raise Host::Error.new("couldn't refresh the image: #{error.message}")
      end

      def self.manifest_path(path : String) : String
        File.join(File.dirname(path), ".#{File.basename(path)}.json")
      end

      def self.manifest(path : String) : HostTypes::ImageManifest?
        HostTypes::ImageManifest.from_json(File.read(manifest_path(path)))
      rescue File::Error | JSON::ParseException | JSON::SerializableError
        nil
      end

      private def up_to_date(path : String, expected : Parsers::Checksums::Found) : String?
        return nil unless File.file?(path)
        manifest = ImageFetcher.manifest(path) || return nil
        known = expected.algorithm == "sha512" ? manifest.sha512 : manifest.sha256
        known == expected.hex ? manifest.sha256 : nil
      end

      private def write_manifest(path : String, manifest : HostTypes::ImageManifest) : Nil
        target = ImageFetcher.manifest_path(path)
        File.write("#{target}.new", manifest.to_json, perm: 0o644)
        File.rename("#{target}.new", target)
      rescue error : File::Error
        Log.warn { "couldn't write the image notes for #{path}: #{error.message}" }
      end

      private def file_name_for(source_url : String) : String
        file_name = File.basename(URI.parse(source_url).path)
        raise Host::Error.new("couldn't work out a file name from #{source_url}") if file_name.empty? || file_name == "/"
        file_name
      end

      private def expected_digest(checksum_url : String, file_name : String) : Parsers::Checksums::Found
        body = get(checksum_url) { |response| response.body_io.gets_to_end }
        Parsers::Checksums.find_digest(body, file_name) || raise Host::Error.new("no checksum for #{file_name} in #{checksum_url}")
      end

      def download(url : String, partial : String, reporter : Jobs::Reporter, sha512 : Bool = false, limit : Int64? = nil, guard : Proc(String, Nil)? = nil, headers : Proc(HTTP::Headers, Nil)? = nil) : Hash(String, String)
        digest = Digest::SHA256.new
        long_digest = sha512 ? Digest::SHA512.new : nil
        done = 0_i64
        started = Time.instant
        last_report = started
        get(url, guard: guard) do |response|
          total = response.headers["Content-Length"]?.try(&.to_i64?)
          headers.try(&.call(response.headers))
          File.open(partial, "w", 0o644) do |file|
            buffer = Bytes.new(256 * 1024)
            while (count = response.body_io.read(buffer)) > 0
              chunk = buffer[0, count]
              file.write(chunk)
              digest.update(chunk)
              long_digest.try(&.update(chunk))
              done += count
              if (cap = limit) && done > cap
                raise Host::Error.new("the download is bigger than the #{cap // (1024 * 1024)} MB it's allowed to use, so it was stopped")
              end
              now = Time.instant
              if now - last_report >= PROGRESS_EVERY
                last_report = now
                elapsed = (now - started).total_seconds
                reporter.progress("downloading", bytes_done: done, bytes_total: total, rate: elapsed > 0 ? (done / elapsed).to_i64 : nil)
                reporter.check_cancelled!
              end
            end
          end
        end
        result = {"sha256" => digest.hexfinal}
        long_digest.try { |value| result["sha512"] = value.hexfinal }
        result
      end

      private def check_scheme(url : String) : Nil
        scheme = URI.parse(url).scheme
        return if scheme == "https"
        return if !require_https && scheme == "http"
        raise Host::Error.new("image links must be https: #{url}")
      end

      def get(url : String, redirects : Int32 = 0, guard : Proc(String, Nil)? = nil, &block : HTTP::Client::Response -> T) : T forall T
        raise Host::Error.new("too many redirects fetching #{url}") if redirects > MAX_REDIRECTS
        check_scheme(url)
        guard.try(&.call(url))
        uri = URI.parse(url)
        client = HTTP::Client.new(uri)
        client.connect_timeout = connect_timeout
        client.read_timeout = read_timeout
        begin
          client.get(uri.request_target) do |response|
            if response.status.redirection? && (location = response.headers["Location"]?)
              target = uri.resolve(location).to_s
              response.body_io.skip_to_end
              return get(target, redirects + 1, guard, &block)
            end
            raise Host::Error.new("#{url} answered #{response.status_code}") unless response.status.success?
            return yield response
          end
        rescue error : IO::Error | Socket::Error | OpenSSL::SSL::Error
          raise Host::Error.new("couldn't fetch #{url}: #{error.message}")
        ensure
          client.close
        end
      end
    end
  end
end
