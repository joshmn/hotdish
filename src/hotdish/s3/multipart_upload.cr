module Hotdish
  module S3
    class MultipartUpload
      @secure : Bool
      @bucket : String

      def initialize(@owner : Client, @client : Awscr::S3::Client, @parts : PartUploader, @part_size : Int64)
        @bucket = @owner.target.bucket
        @secure = @owner.resolved.uri.scheme == "https"
      end

      def call(key : String, io : IO, size_hint : Int64? = nil, cancel : Proc(Nil)? = nil, before_complete : Proc(Nil)? = nil, &progress : Int64 ->) : Upload
        part_size = part_size_for(size_hint)
        digest = Digest::SHA256.new
        first = Bytes.new(part_size)
        first_size = fill(io, first, digest, cancel)
        if first_size < part_size
          before_complete.try &.call
          @parts.put_checked(key, first[0, first_size])
          progress.call(first_size.to_i64)
          return Upload.new(first_size.to_i64, digest.hexfinal, 1)
        end
        multipart(key, io, first, part_size, digest, cancel, before_complete, progress)
      end

      private def multipart(key : String, io : IO, first : Bytes, part_size : Int32, digest : Digest::SHA256, cancel : Proc(Nil)?, before_complete : Proc(Nil)?, progress : Proc(Int64, Nil)) : Upload
        upload_id = RetryPolicy.new.wrap { @client.start_multipart_upload(@bucket, key).upload_id }
        parts = [] of Awscr::S3::Response::UploadPartOutput
        failure = nil.as(::Exception?)
        uploaded = 0_i64
        workers = @owner.transfer.workers
        work = Channel({Int32, Bytes, Int32}).new(workers)
        free = Channel(Bytes).new(workers + 1)
        finished = Channel(Nil).new(workers)
        lock = Mutex.new
        joined = false
        unsigned = @secure
        workers.times do
          spawn(name: "s3-upload-parts") do
            while (item = work.receive?)
              number, buffer, size = item
              begin
                if failure.nil?
                  part = @parts.upload_part(key, upload_id, number, buffer[0, size], unsigned)
                  lock.synchronize do
                    parts << part
                    uploaded += size
                    progress.call(uploaded)
                  end
                end
              rescue ex
                failure ||= ex
              ensure
                free.send(buffer)
              end
            end
            finished.send(nil)
          end
        end
        allocated = 1
        total = 0_i64
        begin
          number = 1
          total += part_size
          work.send({number, first, part_size})
          loop do
            raise failure.not_nil! if failure
            buffer = if allocated < workers + 1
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
          workers.times { finished.receive }
          joined = true
          raise failure.not_nil! if failure
          cancel.try &.call
          before_complete.try &.call
          RetryPolicy.new.wrap { @client.complete_multipart_upload(@bucket, key, upload_id, parts.sort_by(&.part_number)) }
          Upload.new(total, digest.hexfinal, number)
        rescue ex
          work.close unless work.closed?
          workers.times { finished.receive } unless joined
          @owner.abort_upload(key, upload_id)
          raise ex
        end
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
    end
  end
end
