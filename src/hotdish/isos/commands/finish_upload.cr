module Hotdish
  module Isos
    module Commands
      class FinishUpload
        def initialize(@iso : Iso, @sha256 : String?, @actor : Audit::Actor)
        end

        def call : Iso
          upload_id = @iso.upload_id!
          size = @iso.size_bytes || raise Error.new("#{@iso.name} has no size on record")
          expected, sha512 = Isos.parse_checksum(@sha256)
          raise Error.new("uploads can only be checked against a sha256 checksum, and that's a sha512. Use the sha256 or leave it empty") if sha512
          host = Isos.host_for(@iso)
          begin
            added = host.finish_iso_upload(HostTypes::IsoUpload.new(Folder.folder_for(@iso.host_id), upload_id, @iso.name, size), expected)
          rescue error : Host::Error
            message = error.message.to_s
            if message.includes?("thrown away")
              Repo.delete(@iso.id)
            end
            Audit.record("iso.uploaded", @actor, @iso.name, {"host" => host.name, "error" => message}, Audit::Result::Failed)
            raise Error.new(message)
          end
          Repo.set_ready(@iso.id, added.size_bytes, added.sha256)
          Audit.record("iso.uploaded", @actor, @iso.name, {"host" => host.name, "sha256" => added.sha256, "size_bytes" => added.size_bytes.to_s})
          Events.publish("isos:#{@iso.host_id}", "changed", {id: @iso.id})
          Repo.find!(@iso.id)
        end
      end
    end
  end
end
