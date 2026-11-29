require "digest/sha256"
require "digest/md5"
require "base64"
require "awscr-s3"
require "openssl"
require "./endpoint"
require "./client_factory"
require "./upload"

module Hotdish
  module S3
    PART_SIZE = 64_i64 * 1024 * 1024
    MAX_PARTS = 9_000

    class Client
      ATTEMPTS = 5

      class_property backoff : Time::Span = 500.milliseconds

      class ETagMismatch < ::Exception
      end

      getter target : HostTypes::S3Target
      getter resolved : Resolved

      def initialize(@target : HostTypes::S3Target, @part_size : Int64 = PART_SIZE, read_timeout : Time::Span = 5.minutes, resolved : Resolved? = nil)
        @resolved = resolved || Endpoint.resolve(@target)
        factory = ClientFactory.new(@target.bucket, @resolved.virtual_host, read_timeout)
        signer = Awscr::S3::SignerFactory.get(@target.region, @target.access_key, @target.secret_key, :v4)
        @raw = Awscr::S3::Http.new(signer, @resolved.uri, factory, max_retries: 3)
        @client = Awscr::S3::Client.new(
          @target.region,
          @target.access_key,
          @target.secret_key,
          endpoint: @resolved.uri.to_s,
          client_factory: factory,
          max_retries: 3
        )
      end

      def style : String
        @resolved.virtual_host ? "virtual host" : "path style"
      end

      def put(key : String, body : String | Bytes) : Nil
        bytes = body.is_a?(String) ? body.to_slice : body
        put_checked(key, bytes)
      end

      def get(key : String, limit : Int64 = 16_i64 * 1024 * 1024) : String
        size = head(key) || raise Error.new("there's no object #{key} in the bucket")
        raise Error.new("s3 object #{key} is #{size} bytes, over the #{limit} byte limit for reading it") if size > limit
        wrap { @client.get_object(bucket, key).body }
      end

      def head(key : String) : Int64?
        retrying { @client.head_object(bucket, key).size.to_i64 }
      rescue ex : Awscr::S3::Exception
        return nil if ex.status == HTTP::Status::NOT_FOUND
        raise Error.new(describe(ex))
      rescue ex : IO::Error | Socket::Error | OpenSSL::Error
        raise Error.new(describe(ex))
      end

      def delete(key : String) : Nil
        wrap { @client.delete_object(bucket, key) }
      end

      def list(prefix : String) : Array(String)
        keys = [] of String
        wrap do
          keys.clear
          @client.list_objects(bucket, prefix: prefix).each do |page|
            page.contents.each { |object| keys << object.key }
          end
        end
        keys
      end

      def delete_prefix(prefix : String) : Int32
        keys = list(prefix)
        keys.each { |key| delete(key) }
        keys.size
      end

      def incomplete_uploads(prefix : String) : Array({String, String})
        found = [] of {String, String}
        key_marker = nil.as(String?)
        id_marker = nil.as(String?)
        loop do
          query = HTTP::Params.build do |params|
            params.add "uploads", ""
            params.add "prefix", prefix
            params.add "key-marker", key_marker if key_marker
            params.add "upload-id-marker", id_marker if id_marker
          end
          body = wrap { @raw.get("/#{bucket}?#{query}").body }
          document = XML.parse(body)
          document.xpath_nodes("//*[local-name()='Upload']").each do |upload|
            key = upload.xpath_string("string(*[local-name()='Key'])")
            id = upload.xpath_string("string(*[local-name()='UploadId'])")
            found << {key, id} unless key.empty? || id.empty?
          end
          break unless document.xpath_string("string(//*[local-name()='IsTruncated'])") == "true"
          key_marker = document.xpath_string("string(//*[local-name()='NextKeyMarker'])").presence
          id_marker = document.xpath_string("string(//*[local-name()='NextUploadIdMarker'])").presence
          break unless key_marker
        end
        found
      end

      def abort_incomplete(prefix : String) : Int32
        uploads = incomplete_uploads(prefix)
        uploads.each { |(key, id)| abort_upload(key, id) }
        uploads.size
      end

      def download_stream(key : String, io : IO, cancel : Proc(Nil)? = nil, & : Int64, Int64? ->) : Int64
        expected = head(key) || raise Error.new("there's no object #{key} in the bucket")
        done = 0_i64
        failures = 0
        while done < expected
          cancel.try &.call
          before = done
          begin
            read_range(key, io, done, cancel) do |read|
              done += read
              yield done, expected
            end
            raise IO::EOFError.new("s3 closed the download at #{done} of #{expected} bytes") if done < expected
          rescue ex : Awscr::S3::Exception | IO::Error | Socket::Error | OpenSSL::Error | XML::Error
            failures = 0 if done > before
            if failures >= ATTEMPTS - 1 || (ex.is_a?(Awscr::S3::Exception) && !transient?(ex.status) && !ex.status.nil?)
              raise Error.new(describe(ex))
            end
            failures += 1
            nap(failures)
          end
        end
        done
      end

      private def read_range(key : String, io : IO, from : Int64, cancel : Proc(Nil)?, & : Int32 ->) : Nil
        headers = {} of String => String
        headers["Range"] = "bytes=#{from}-" if from > 0
        @client.get_object(bucket, key, headers, retries: 0) do |response|
          if from > 0
            range = response.headers["Content-Range"]?
            raise Error.new("s3 ignored the range request for #{key}") unless range && range.starts_with?("bytes #{from}-")
          end
          buffer = Bytes.new(1024 * 1024)
          while (read = response.body_io.read(buffer)) > 0
            cancel.try &.call
            begin
              io.write(buffer[0, read])
            rescue ex : IO::Error
              raise Error.new("couldn't pass the downloaded data to the next stage: #{ex.message}")
            end
            yield read
          end
        end
      end

      def upload_stream(key : String, io : IO, size_hint : Int64? = nil, cancel : Proc(Nil)? = nil, before_complete : Proc(Nil)? = nil, &progress : Int64 ->) : Upload
        part_size = part_size_for(size_hint)
        digest = Digest::SHA256.new
        first = Bytes.new(part_size)
        first_size = fill(io, first, digest, cancel)
        if first_size < part_size
          before_complete.try &.call
          put_checked(key, first[0, first_size])
          progress.call(first_size.to_i64)
          return Upload.new(first_size.to_i64, digest.hexfinal, 1)
        end
        multipart(key, io, first, part_size, digest, cancel, before_complete, progress)
      end

      private def multipart(key : String, io : IO, first : Bytes, part_size : Int32, digest : Digest::SHA256, cancel : Proc(Nil)?, before_complete : Proc(Nil)?, progress : Proc(Int64, Nil)) : Upload
        upload_id = wrap { @client.start_multipart_upload(bucket, key).upload_id }
        parts = [] of Awscr::S3::Response::UploadPartOutput
        failure = nil.as(::Exception?)
        uploaded = 0_i64
        work = Channel({Int32, Bytes, Int32}).new(1)
        free = Channel(Bytes).new(2)
        finished = Channel(Nil).new(1)
        joined = false
        unsigned = @resolved.uri.scheme == "https"
        spawn(name: "s3-upload-parts") do
          while (item = work.receive?)
            number, buffer, size = item
            begin
              if failure.nil?
                parts << upload_part(key, upload_id, number, buffer[0, size], unsigned)
                uploaded += size
                progress.call(uploaded)
              end
            rescue ex
              failure ||= ex
            ensure
              free.send(buffer)
            end
          end
          finished.send(nil)
        end
        allocated = 1
        total = 0_i64
        begin
          number = 1
          total += part_size
          work.send({number, first, part_size})
          loop do
            raise failure.not_nil! if failure
            buffer = if allocated < 2
                       allocated += 1
                       Bytes.new(part_size)
                     else
                       free.receive
                     end
            size = fill(io, buffer, digest, cancel)
            break if size == 0
            number += 1
            raise Error.new("upload needs more than #{MAX_PARTS} parts, the size hint is missing or too small") if number > MAX_PARTS
            total += size
            work.send({number, buffer, size})
            break if size < part_size
          end
          work.close
          finished.receive
          joined = true
          raise failure.not_nil! if failure
          cancel.try &.call
          before_complete.try &.call
          wrap { @client.complete_multipart_upload(bucket, key, upload_id, parts.sort_by(&.part_number)) }
          Upload.new(total, digest.hexfinal, number)
        rescue ex
          work.close unless work.closed?
          finished.receive unless joined
          abort_upload(key, upload_id)
          raise ex
        end
      end

      private def upload_part(key : String, upload_id : String, number : Int32, chunk : Bytes, unsigned : Bool) : Awscr::S3::Response::UploadPartOutput
        digest = Digest::MD5.digest(chunk)
        headers = {"Content-MD5" => Base64.strict_encode(digest)}
        headers["X-Amz-Content-Sha256"] = "UNSIGNED-PAYLOAD" if unsigned
        wrap do
          output = @client.upload_part(bucket, key, upload_id, number, memory(chunk), headers, retries: 0)
          verify_etag(output.etag, digest.hexstring, "part #{number}")
          output
        end
      end

      private def put_checked(key : String, bytes : Bytes) : Nil
        digest = Digest::MD5.digest(bytes)
        headers = {"Content-MD5" => Base64.strict_encode(digest)}
        wrap do
          output = @client.put_object(bucket, key, bytes, headers, retries: 0)
          verify_etag(output.etag, digest.hexstring, key)
        end
      end

      private def memory(chunk : Bytes) : IO::Memory
        {% if compare_versions(Crystal::VERSION, "1.21.0") >= 0 %}
          IO::Memory.new(chunk, writable: false)
        {% else %}
          IO::Memory.new(chunk, writeable: false)
        {% end %}
      end

      private def verify_etag(etag : String, expected : String, what : String) : Nil
        clean = etag.delete('"').downcase
        return unless clean.matches?(/\A[0-9a-f]{32}\z/)
        raise ETagMismatch.new("s3 stored #{what} with checksum #{clean}, but the checksum we sent was #{expected}") unless clean == expected
      end

      def abort_upload(key : String, upload_id : String) : Nil
        @client.abort_multipart_upload(bucket, key, upload_id)
      rescue
        nil
      end

      private def fill(io : IO, buffer : Bytes, digest : Digest::SHA256, cancel : Proc(Nil)?) : Int32
        filled = 0
        while filled < buffer.size
          cancel.try &.call
          read = io.read(buffer[filled, buffer.size - filled])
          break if read == 0
          filled += read
        end
        digest.update(buffer[0, filled])
        filled
      end

      private def part_size_for(size_hint : Int64?) : Int32
        wanted = @part_size
        if size_hint && size_hint > 0
          wanted = {wanted, (size_hint // MAX_PARTS) + 1}.max
        end
        {wanted, Int32::MAX.to_i64 // 2}.min.to_i32
      end

      private def bucket : String
        @target.bucket
      end

      private def wrap(&)
        retrying { yield }
      rescue ex : Awscr::S3::Exception
        raise Error.new(describe(ex))
      rescue ex : IO::Error | Socket::Error | OpenSSL::Error | XML::Error | ETagMismatch
        raise Error.new(describe(ex))
      end

      private def retrying(&)
        attempt = 0
        loop do
          begin
            return yield
          rescue ex : Awscr::S3::Exception
            raise ex if attempt >= ATTEMPTS - 1 || !transient?(ex.status)
          rescue ex : IO::Error | Socket::Error | OpenSSL::Error | ETagMismatch
            raise ex if attempt >= ATTEMPTS - 1
          end
          attempt += 1
          nap(attempt)
        end
      end

      private def transient?(status : HTTP::Status?) : Bool
        return false unless status
        status.value >= 500 || status.value == 429 || status.value == 408
      end

      private def nap(attempt : Int32) : Nil
        delay = Client.backoff * (2 ** (attempt - 1))
        sleep([delay, 30.seconds].min)
      end

      private def describe(ex : ::Exception) : String
        message = ex.message.presence || ex.class.name
        "the s3 request failed: #{message}"
      end
    end
  end
end
