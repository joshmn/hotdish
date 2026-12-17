module Hotdish
  module Isos
    module Commands
      class SetFolder
        def initialize(@host : Host, @raw : String, @actor : Audit::Actor)
        end

        def call : String?
          folder = @raw.strip.presence
          checked = folder.try { |value| Folder.check_folder!(value) }
          previous = Folder.folder_for(@host.id)
          wanted = checked || Folder.default_folder
          if wanted != previous
            Folder.refuse_busy_folder!(@host.id, previous, "")
            raise Error.new(@host.iso_refusal) unless @host.supports?("isos")
            begin
              @host.prepare_iso_folder(wanted)
            rescue error : Host::Error
              Audit.record("host.iso_folder", @actor, @host.name, {"folder" => wanted, "error" => error.message.to_s}, Audit::Result::Failed)
              raise Error.new(error.message.to_s)
            end
          end
          Folder.save(@host.id, checked)
          Audit.record("host.iso_folder", @actor, @host.name, {"folder" => wanted, "previous" => previous})
          checked
        end
      end
    end
  end
end
