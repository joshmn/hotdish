module Hotdish
  module Isos
    module Commands
      class Delete
        def initialize(@iso : Iso, @actor : Audit::Actor)
        end

        def call : Nil
          users = Repo.users(@iso.id)
          unless users.empty?
            message = "#{users.join(", ")} #{users.size == 1 ? "has" : "have"} #{@iso.name} in the CD drive. Eject #{users.size == 1 ? "it" : "them"} from #{users.size == 1 ? "that VM" : "those VMs"} first"
            Audit.record("iso.delete", @actor, @iso.name, {"error" => message}, Audit::Result::Failed)
            raise InUse.new(message)
          end
          raise Error.new("#{@iso.name} is still downloading. Cancel the job first") if @iso.status == "downloading"
          return AbortUpload.new(@iso, @actor).call if @iso.status == "uploading"
          host = Isos.host_for(@iso)
          if @iso.ready? || @iso.source == "found"
            begin
              host.delete_iso(Folder.folder_for(@iso.host_id), @iso.name)
            rescue error : Host::Error
              Audit.record("iso.delete", @actor, @iso.name, {"host" => host.name, "error" => error.message.to_s}, Audit::Result::Failed)
              raise Error.new(error.message.to_s)
            end
          end
          Repo.delete(@iso.id)
          Audit.record("iso.delete", @actor, @iso.name, {"host" => host.name, "folder" => Folder.folder_for(@iso.host_id)})
          Events.publish("isos:#{@iso.host_id}", "changed", {id: @iso.id})
        end
      end
    end
  end
end
