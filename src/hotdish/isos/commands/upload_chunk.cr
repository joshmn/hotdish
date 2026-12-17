module Hotdish
  module Isos
    module Commands
      class UploadChunk
        def initialize(@iso : Iso, @offset : Int64, @data : Bytes)
        end

        def call : Int64
          upload_id = @iso.upload_id!
          raise Error.new("an upload chunk can't be bigger than #{IsoRules::CHUNK_BYTES // (1024 * 1024)} MB") if @data.size > IsoRules::CHUNK_BYTES
          host = Isos.host_for(@iso)
          host.iso_upload_chunk(upload_id, @offset, @data)
        rescue error : Host::Error
          raise Error.new(error.message.to_s)
        end
      end
    end
  end
end
