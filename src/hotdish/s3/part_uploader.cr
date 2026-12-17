module Hotdish
  module S3
    class PartUploader
      def initialize(@client : Awscr::S3::Client, @bucket : String)
      end

      def upload_part(key : String, upload_id : String, number : Int32, chunk : Bytes, unsigned : Bool) : Awscr::S3::Response::UploadPartOutput
        digest = Digest::MD5.digest(chunk)
        headers = {"Content-MD5" => Base64.strict_encode(digest)}
        headers["X-Amz-Content-Sha256"] = "UNSIGNED-PAYLOAD" if unsigned
        RetryPolicy.new.wrap do
          output = @client.upload_part(@bucket, key, upload_id, number, memory(chunk), headers, retries: 0)
          verify_etag(output.etag, digest.hexstring, "part #{number}")
          output
        end
      end

      def put_checked(key : String, bytes : Bytes) : Nil
        digest = Digest::MD5.digest(bytes)
        headers = {"Content-MD5" => Base64.strict_encode(digest)}
        RetryPolicy.new.wrap do
          output = @client.put_object(@bucket, key, bytes, headers, retries: 0)
          verify_etag(output.etag, digest.hexstring, key)
        end
      end

      private def memory(chunk : Bytes) : IO::Memory
        {% if compare_versions(Crystal::VERSION, "1.21.0") >= 0 %}
          IO::Memory.new(chunk, writable: false)
        {% else %}
          IO::Memory.new(chunk, writeable: false)
        {% end %}
      end

      private def verify_etag(etag : String, expected : String, what : String) : Nil
        clean = etag.delete('"').downcase
        return unless clean.matches?(/\A[0-9a-f]{32}\z/)
        raise Client::ETagMismatch.new("s3 stored #{what} with checksum #{clean}, but the checksum we sent was #{expected}") unless clean == expected
      end
    end
  end
end
