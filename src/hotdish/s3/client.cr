require "./transport"
require "digest/sha256"
require "awscr-s3"
require "openssl"
require "./endpoint"

module Hotdish
  module S3
    PART_SIZE = 64_i64 * 1024 * 1024
    MAX_PARTS = 9_000

    record Upload, bytes : Int64, sha256 : String, parts : Int32

    class Client
      getter target : HostTypes::S3Target
      getter resolved : Resolved

      def initialize(@target : HostTypes::S3Target, @part_size : Int64 = PART_SIZE, read_timeout : Time::Span = 5.minutes, resolved : Resolved? = nil)
        @resolved = resolved || Endpoint.resolve(@target)
        factory = ClientFactory.new(@target.bucket, @resolved.virtual_host, read_timeout)
        @client = Adapter.new(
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
        wrap { @client.put_object(bucket, key, body) }
      end

      def get(key : String) : String
        wrap { @client.get_object(bucket, key).body }
      end

      def head(key : String) : Int64?
        @client.head_object(bucket, key).size.to_i64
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

      def download_stream(key : String, io : IO, cancel : Proc(Nil)? = nil, & : Int64, Int64? ->) : Int64
        done = 0_i64
        head(key) || raise Error.new("there's no object #{key} in the bucket")
        wrap do
          @client.get_object(bucket, key) do |response|
            total = response.headers["Content-Length"]?.try(&.to_i64?)
            buffer = Bytes.new(1024 * 1024)
            while (read = response.body_io.read(buffer)) > 0
              cancel.try &.call
              io.write(buffer[0, read])
              done += read
              yield done, total
            end
          end
        end
        done
      end

      def upload_stream(key : String, io : IO, size_hint : Int64? = nil, cancel : Proc(Nil)? = nil, before_complete : Proc(Nil)? = nil, &progress : Int64 ->) : Upload
        part_size = part_size_for(size_hint)
        digest = Digest::SHA256.new
        first = Bytes.new(part_size)
        first_size = fill(io, first, digest, cancel)
        if first_size < part_size
          before_complete.try &.call
          wrap { @client.put_object(bucket, key, first[0, first_size]) }
          progress.call(first_size.to_i64)
          return Upload.new(first_size.to_i64, digest.final.hexstring, 1)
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
          Upload.new(total, digest.final.hexstring, number)
        rescue ex
          work.close unless work.closed?
          finished.receive unless joined
          abort_upload(key, upload_id)
          raise ex
        end
      end

      private def upload_part(key : String, upload_id : String, number : Int32, chunk : Bytes, unsigned : Bool) : Awscr::S3::Response::UploadPartOutput
        part_io = IO::Memory.new(chunk, writeable: false)

        headers = unsigned ? {"X-Amz-Content-Sha256" => "UNSIGNED-PAYLOAD"} : {} of String => String
        wrap { @client.upload_part(bucket, key, upload_id, number, part_io, headers) }
      end

      private def abort_upload(key : String, upload_id : String) : Nil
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
        yield
      rescue ex : Awscr::S3::Exception
        raise Error.new(describe(ex))
      rescue ex : IO::Error | Socket::Error | OpenSSL::Error | XML::Error
        raise Error.new(describe(ex))
      end

      private def describe(ex : ::Exception) : String
        message = ex.message.presence || ex.class.name
        "the s3 request failed: #{message}"
      end
    end
  end
end
