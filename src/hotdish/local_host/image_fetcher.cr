require "../files"
require "digest/sha256"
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
        file_name = File.basename(URI.parse(source_url).path)
        raise Host::Error.new("couldn't work out a file name from #{source_url}") if file_name.empty? || file_name == "/"
        Dir.mkdir_p(File.dirname(image.path))
        partial = "#{image.path}.partial"
        begin
          reporter.phase("fetching checksums")
          expected = expected_digest(checksum_url, file_name)
          reporter.check_cancelled!
          reporter.phase("downloading #{file_name}")
          actual = download(source_url, partial, reporter)
          unless actual == expected
            raise Host::Error.new("checksum mismatch for #{file_name}: expected #{expected}, got #{actual}")
          end
          reporter.phase("swapping in #{file_name}")
          File.rename(partial, image.path)
          reporter.log("#{image.name} updated, sha256 #{actual}")
          actual
        ensure
          Hotdish.delete_file?(partial)
        end
      rescue error : File::Error
        raise Host::Error.new("couldn't refresh the image: #{error.message}")
      end

      private def expected_digest(checksum_url : String, file_name : String) : String
        body = get(checksum_url) { |response| response.body_io.gets_to_end }
        Parsers::Checksums.find(body, file_name) || raise Host::Error.new("no checksum for #{file_name} in #{checksum_url}")
      end

      private def download(url : String, partial : String, reporter : Jobs::Reporter) : String
        digest = Digest::SHA256.new
        done = 0_i64
        started = Time.monotonic
        last_report = started
        get(url) do |response|
          total = response.headers["Content-Length"]?.try(&.to_i64?)
          File.open(partial, "w", 0o644) do |file|
            buffer = Bytes.new(256 * 1024)
            while (count = response.body_io.read(buffer)) > 0
              chunk = buffer[0, count]
              file.write(chunk)
              digest.update(chunk)
              done += count
              now = Time.monotonic
              if now - last_report >= PROGRESS_EVERY
                last_report = now
                elapsed = (now - started).total_seconds
                reporter.progress("downloading", bytes_done: done, bytes_total: total, rate: elapsed > 0 ? (done / elapsed).to_i64 : nil)
                reporter.check_cancelled!
              end
            end
          end
        end
        digest.final.hexstring
      end

      private def check_scheme(url : String) : Nil
        scheme = URI.parse(url).scheme
        return if scheme == "https"
        return if !require_https && scheme == "http"
        raise Host::Error.new("image links must be https: #{url}")
      end

      private def get(url : String, redirects : Int32 = 0, &block : HTTP::Client::Response -> T) : T forall T
        raise Host::Error.new("too many redirects fetching #{url}") if redirects > MAX_REDIRECTS
        check_scheme(url)
        uri = URI.parse(url)
        client = HTTP::Client.new(uri)
        client.connect_timeout = connect_timeout
        client.read_timeout = read_timeout
        begin
          client.get(uri.request_target) do |response|
            if response.status.redirection? && (location = response.headers["Location"]?)
              target = uri.resolve(location).to_s
              response.body_io.skip_to_end
              return get(target, redirects + 1, &block)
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
