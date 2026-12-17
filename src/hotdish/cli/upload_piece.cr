module Hotdish
  module CLI
    class UploadPiece
      def upload_piece(api : Client, iso_id : Int64, offset : Int64, bytes : Bytes) : Int64
        attempt = 0
        loop do
          begin
            return api.put_bytes("/api/v1/isos/#{iso_id}/upload", {"offset" => offset.to_s}, bytes)["offset"].as_i64
          rescue error : ConnectionError | ApiError
            raise error if error.is_a?(ApiError) && error.status < 500
            attempt += 1
            raise Failure.new("the upload stopped at #{offset // (1024 * 1024)} MB: #{error.message}. run the same command again to resume") if attempt >= 3
            sleep (2 * attempt).seconds
          end
        end
      end
    end
  end
end
