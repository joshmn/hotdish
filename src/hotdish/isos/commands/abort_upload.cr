module Hotdish
  module Isos
    module Commands
      class AbortUpload
        def initialize(@iso : Iso, @actor : Audit::Actor)
        end

        def call : Nil
          raise Error.new("#{@iso.name} isn't being uploaded") unless @iso.status == "uploading"
          if upload_id = @iso.upload_id
            begin
              Isos.host_for(@iso).abort_iso_upload(upload_id)
            rescue error : Host::Error | VMs::Error
              Log.warn { "couldn't clean up the upload of #{@iso.name}: #{error.message}" }
            end
          end
          Repo.delete(@iso.id)
          Audit.record("iso.upload_cancelled", @actor, @iso.name, {"host_id" => @iso.host_id.to_s})
        end
      end
    end
  end
end
