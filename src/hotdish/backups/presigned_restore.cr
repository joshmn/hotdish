module Hotdish
  module Backups
    class PresignedRestore
      def with_urls(request : HostTypes::RestoreRequest, source : HostTypes::S3Target, size_bytes : Int64, reporter : Jobs::Reporter) : HostTypes::RestoreRequest
        earlier = request.chain.sum { |piece| piece.size_bytes + piece.disks.sum(0_i64, &.size_bytes) }
        ttl = S3::Presign.ttl_for(size_bytes + earlier + request.data_disks.sum(0_i64, &.size_bytes))
        urls = S3::Presign.restore_urls(source, request.object_prefix, Naming::RESTORE_OBJECTS + request.data_disks.map(&.object), ttl)
        unless request.chain.empty?
          pieces = request.chain.to_h { |piece| {piece.object_prefix, S3::Presign.url(source, piece.object_prefix + Naming::DISK_OBJECT, ttl)} }
          urls = urls.copy_with(pieces: pieces)
          unless request.data_disks.empty?
            objects = request.chain.to_h do |piece|
              {piece.object_prefix, request.data_disks.to_h { |disk| {Naming.data_disk_object(disk.name), S3::Presign.url(source, piece.object_prefix + Naming.data_disk_object(disk.name), ttl)} }}
            end
            urls = urls.copy_with(piece_objects: objects)
          end
        end
        reporter.log("made download links for the backup, good for #{ttl.total_hours.round.to_i} hours, so the target host never gets the bucket keys")
        request.copy_with(s3: nil, urls: urls)
      end

      def redacting(request : HostTypes::RestoreRequest, &)
        yield
      rescue ex : Jobs::Cancelled
        raise ex
      rescue ex
        urls = request.urls
        raise ex unless urls
        message = ex.message.to_s
        clean = Shell.redact(message, urls.secrets)
        raise ex if clean == message
        raise Error.new(clean)
      end
    end
  end
end
