require "awscr-s3"
require "./client_factory"

module Awscr
  module S3
    class Exception
      property status : HTTP::Status? = nil
    end
  end
end

module Hotdish
  module S3
    class Http < Awscr::S3::Http
      def initialize(signer : Awscr::Signer::Signers::Interface, endpoint : URI, @factory : ClientFactory, max_retries : Int32 = 0)
        super(signer, "us-east-1", endpoint.to_s)
      end

      private def signed_client : HTTP::Client
        client = @factory.acquire_raw_client(@endpoint)
        signer = @signer
        client.before_request do |request|
          if signer.is_a?(Awscr::Signer::Signers::V4)
            signer.sign(request, encode_path: false)
          else
            signer.sign(request)
          end
        end
        client
      end

      private def checked(response : HTTP::Client::Response) : HTTP::Client::Response
        return response if response.status.success?
        error = Awscr::S3::Exception.new("s3 returned #{response.status_code}")
        error.status = response.status
        raise error
      end

      private def exec(method, path, headers, body = nil)
        client = signed_client
        begin
          checked(client.exec(method, path, headers, body))
        ensure
          @factory.release(client)
        end
      end

      private def exec(method, path, headers, body = nil, &)
        client = signed_client
        begin
          client.exec(method, path, headers, body) { |response| yield checked(response) }
        ensure
          @factory.release(client)
        end
      end
    end

    class Adapter < Awscr::S3::Client
      def initialize(region : String, access_key : String, secret_key : String, endpoint : String, client_factory : ClientFactory, max_retries : Int32 = 0)
        super(region, access_key, secret_key, endpoint: endpoint)
        @transport = Http.new(@signer, URI.parse(endpoint), client_factory)
      end

      private def http
        @transport
      end

      def get_object(bucket, object : String, headers : Hash(String, String), retries : Int32 = 0, &)
        http.get("/#{bucket}/#{Awscr::S3::Util.encode(object)}", headers: headers) { |response| yield response }
      end

      def put_object(bucket, object : String, body : IO | String | Bytes, headers : Hash(String, String), retries : Int32 = 0)
        response = http.put("/#{bucket}/#{Awscr::S3::Util.encode(object)}", body, headers)
        Awscr::S3::Response::PutObjectOutput.from_response(response)
      end

      def upload_part(bucket : String, object : String, upload_id : String, part_number : Int32, part : IO | String, headers : Hash(String, String), retries : Int32 = 0)
        response = http.put("/#{bucket}/#{Awscr::S3::Util.encode(object)}?partNumber=#{part_number}&uploadId=#{URI.encode_www_form(upload_id)}", part, headers)
        Awscr::S3::Response::UploadPartOutput.new(response.headers["ETag"], part_number, upload_id)
      end
    end
  end
end
