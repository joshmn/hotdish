require "./restore_proxy"

module Hotdish
  module Backups
    class PresignedRestore
      def run(request : HostTypes::RestoreRequest, backup : Backup, host : Host, reporter : Jobs::Reporter) : Nil
        target = Copies.source(backup, probe: true)
        reporter.log("restoring from #{target.name}")
        prepared = if host.id == backup.host_id || (target.sftp && host.is_a?(LocalHost))
                     Destinations.check_host(host, [target])
                     target.legacy? ? request.copy_with(s3: target.s3) : request.copy_with(s3: nil, destination: target)
                   else
                     Destinations.check_host(host, [target]) if target.sftp || target.transfer.download_kib > 0
                     with_urls(request, target, host.id, reporter)
                   end
        redacting(prepared) { host.restore(prepared, reporter) }
      end

      private def with_urls(request : HostTypes::RestoreRequest, source : HostTypes::BackupTarget, host_id : Int64, reporter : Jobs::Reporter) : HostTypes::RestoreRequest
        earlier = request.chain.sum { |piece| piece.size_bytes + piece.disks.sum(0_i64, &.size_bytes) }
        ttl = S3::Presign.ttl_for(request.expected_size_bytes + earlier + request.data_disks.sum(0_i64, &.size_bytes), source.transfer.download_kib)
        expires = (Time.utc + ttl).to_unix
        link = ->(key : String) do
          if s3 = source.s3
            S3::Presign.url(s3, source.key(key), ttl)
          else
            RestoreProxy.url(host_id, source.id, key, expires)
          end
        end
        names = Naming::RESTORE_OBJECTS + request.data_disks.map(&.object)
        objects = names.to_h { |name| {name, link.call(request.object_prefix + name)} }
        pieces = request.chain.to_h { |piece| {piece.object_prefix, link.call(piece.object_prefix + Naming::DISK_OBJECT)} }
        disks = {} of String => Hash(String, String)
        unless request.data_disks.empty?
          request.chain.each do |piece|
            disks[piece.object_prefix] = request.data_disks.to_h { |disk| {disk.object, link.call(piece.object_prefix + disk.object)} }
          end
        end
        urls = HostTypes::RestoreUrls.new(objects, expires, pieces, disks, source.s3 ? source.transfer.download_kib : 0)
        reporter.log("made download links for the backup, good for #{ttl.total_hours.round.to_i} hours, so the target host never gets the storage keys")
        request.copy_with(s3: nil, destination: nil, urls: urls)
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
