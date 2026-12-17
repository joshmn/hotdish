module Hotdish
  module Isos
    module Commands
      class BeginUpload
        def initialize(@host : Host, @name : String, @size_bytes : Int64, @actor : Audit::Actor)
        end

        def call : {Iso, Int64}
          file_name = Inputs::Name.new(@name).call
          raise Error.new("an ISO can't be empty") if @size_bytes <= 0
          raise Error.new("an ISO can't be bigger than #{IsoRules::MAX_BYTES // (1024_i64 * 1024 * 1024)} GB") if @size_bytes > IsoRules::MAX_BYTES
          raise Error.new(@host.iso_refusal) unless @host.supports?("isos")
          if existing = Repo.find_by_name?(@host.id, file_name)
            if existing.status == "uploading" && (upload_id = existing.upload_id) && existing.size_bytes == @size_bytes
              offset = @host.start_iso_upload(HostTypes::IsoUpload.new(Folder.folder_for(@host.id), upload_id, file_name, @size_bytes))
              return {existing, offset}
            end
            raise Error.new("#{@host.name} already has an ISO called #{file_name}")
          end
          upload_id = Random::Secure.hex(16)
          folder = Folder.folder_for(@host.id)
          iso_id = Repo.insert(@host.id, file_name, @actor, source: "upload", status: "uploading", upload_id: upload_id, size: @size_bytes)
          begin
            offset = @host.start_iso_upload(HostTypes::IsoUpload.new(folder, upload_id, file_name, @size_bytes))
          rescue error : Host::Error
            Repo.delete(iso_id)
            Audit.record("iso.upload", @actor, file_name, {"host" => @host.name, "error" => error.message.to_s}, Audit::Result::Failed)
            raise Error.new(error.message.to_s)
          end
          Audit.record("iso.upload", @actor, file_name, {"host" => @host.name, "folder" => folder, "size_bytes" => @size_bytes.to_s})
          {Repo.find!(iso_id), offset}
        end
      end
    end
  end
end
