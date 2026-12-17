module Hotdish
  module Backups
    module Pipeline
      class Restore
        def initialize(@request : HostTypes::RestoreRequest, @reporter : Jobs::Reporter)
        end

        def call : Nil
          prefix = @request.object_prefix
          raise Error.new("#{prefix.inspect} isn't a valid backup prefix, not restoring from it") unless Naming.valid_prefix?(prefix)
          raise Error.new("no recorded checksum for #{prefix}, not restoring data the panel can't verify") if @request.expected_sha256.empty? || @request.expected_size_bytes <= 0
          RestoreDownloader.validate_data_disks!(@request)
          Dir.mkdir_p(Paths.scratch)
          client = RestoreDownloader.source_for(@request, @reporter)
          @reporter.phase("checking backup")
          client.head(prefix + Naming::MANIFEST_OBJECT) || raise NotFound.new("#{prefix} has no manifest, so the backup never finished")
          identity = write_identity(@request.age_identity)
          downloader = RestoreDownloader.new(client, @request, identity, @reporter)
          begin
            case @request.mode
            in .in_place? then Pipeline::RestoreInPlace.new(@request, client, downloader, @reporter).call
            in .as_new?   then Pipeline::RestoreAsNew.new(@request, client, downloader, @reporter).call
            in .drill?    then Pipeline::RestoreDrill.new(@request, client, downloader, @reporter).call
            end
          ensure
            File.delete?(identity)
          end
        end

        private def write_identity(identity : String) : String
          path = File.join(Paths.scratch, "identity-#{Random::Secure.hex(8)}")
          File.write(path, identity.ends_with?("\n") ? identity : identity + "\n", perm: 0o600)
          path
        end
      end
    end
  end
end
