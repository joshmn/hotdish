require "./retry_policy"
require "./part_uploader"
require "./multipart_upload"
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
      getter transfer : HostTypes::TransferOptions

      def initialize(@target : HostTypes::S3Target, @part_size : Int64 = PART_SIZE, read_timeout : Time::Span = 5.minutes, resolved : Resolved? = nil, @transfer : HostTypes::TransferOptions = HostTypes::TransferOptions.new)
        @resolved = resolved || Endpoint.resolve(@target)
        @upload_limit = RateLimit.new(transfer.upload_kib)
        factory = ClientFactory.new(@target.bucket, @resolved.virtual_host, read_timeout, @upload_limit)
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
        PartUploader.new(@client, bucket).put_checked(key, bytes)
      end

      def get(key : String, limit : Int64 = 16_i64 * 1024 * 1024) : String
        size = head(key) || raise Error.new("there's no object #{key} in the bucket")
        raise Error.new("s3 object #{key} is #{size} bytes, over the #{limit} byte limit for reading it") if size > limit
        RetryPolicy.new.wrap { @client.get_object(bucket, key).body }
      end

      def head(key : String) : Int64?
        RetryPolicy.new.retrying { @client.head_object(bucket, key).size.to_i64 }
      rescue ex : Awscr::S3::Exception
        return nil if ex.status == HTTP::Status::NOT_FOUND
        raise Error.new(RetryPolicy.new.describe(ex))
      rescue ex : IO::Error | Socket::Error | OpenSSL::Error
        raise Error.new(RetryPolicy.new.describe(ex))
      end

      def delete(key : String) : Nil
        RetryPolicy.new.wrap { @client.delete_object(bucket, key) }
      end

      def list(prefix : String) : Array(String)
        keys = [] of String
        RetryPolicy.new.wrap do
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
          body = RetryPolicy.new.wrap { @raw.get("/#{bucket}?#{query}").body }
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
        limit = RateLimit.new(transfer.download_kib, cancel)
        while done < expected
          cancel.try &.call
          before = done
          begin
            read_range(key, io, done, cancel, limit) do |read|
              done += read
              yield done, expected
            end
            raise IO::EOFError.new("s3 closed the download at #{done} of #{expected} bytes") if done < expected
          rescue ex : Awscr::S3::Exception | IO::Error | Socket::Error | OpenSSL::Error | XML::Error
            failures = 0 if done > before
            if failures >= ATTEMPTS - 1 || (ex.is_a?(Awscr::S3::Exception) && !RetryPolicy.new.transient?(ex.status) && !ex.status.nil?)
              raise Error.new(RetryPolicy.new.describe(ex))
            end
            failures += 1
            RetryPolicy.new.nap(failures)
          end
        end
        done
      end

      private def read_range(key : String, io : IO, from : Int64, cancel : Proc(Nil)?, limit : RateLimit, & : Int32 ->) : Nil
        headers = {} of String => String
        headers["Range"] = "bytes=#{from}-" if from > 0
        @client.get_object(bucket, key, headers, retries: 0) do |response|
          if from > 0
            range = response.headers["Content-Range"]?
            raise Error.new("s3 ignored the range request for #{key}") unless range && range.starts_with?("bytes #{from}-")
          end
          buffer = Bytes.new(limit.chunk_size)
          while (read = response.body_io.read(buffer)) > 0
            cancel.try &.call
            begin
              limit.consume(read)
              io.write(buffer[0, read])
            rescue ex : IO::Error
              raise Error.new("couldn't pass the downloaded data to the next stage: #{ex.message}")
            end
            yield read
          end
        end
      end

      def upload_stream(key : String, io : IO, size_hint : Int64? = nil, cancel : Proc(Nil)? = nil, before_complete : Proc(Nil)? = nil, &progress : Int64 ->) : Upload
        @upload_limit.cancel = cancel
        parts = PartUploader.new(@client, bucket)
        MultipartUpload.new(self, @client, parts, @part_size).call(key, io, size_hint, cancel, before_complete, &progress)
      ensure
        @upload_limit.cancel = nil
      end

      def abort_upload(key : String, upload_id : String) : Nil
        @client.abort_multipart_upload(bucket, key, upload_id)
      rescue
        nil
      end

      private def bucket : String
        @target.bucket
      end
    end
  end
end
