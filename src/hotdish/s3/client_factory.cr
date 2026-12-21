require "awscr-s3"
require "./endpoint"
require "./rate_limit"

module Hotdish
  module S3
    class ClientFactory < Awscr::S3::HttpClientFactory
      def initialize(@bucket : String, @virtual_host : Bool, @read_timeout : Time::Span = 5.minutes, @upload_limit : RateLimit = RateLimit.new(0))
      end

      def acquire_client(endpoint : URI, signer : Awscr::Signer::Signers::Interface) : HTTP::Client
        client = super
        if @upload_limit.enabled?
          client.before_request do |request|
            if request.method == "PUT" && (body = request.body)
              request.body = RateLimit::Reader.new(body, @upload_limit)
            end
          end
        end
        client
      end

      def acquire_raw_client(endpoint : URI) : HTTP::Client
        client = HTTP::Client.new(endpoint)
        client.connect_timeout = 30.seconds
        client.read_timeout = @read_timeout
        client.write_timeout = @read_timeout
        if @virtual_host
          bucket = @bucket
          client.before_request { |request| request.path = Endpoint.strip_bucket(request.path, bucket) }
        end
        client
      end

      def release(client : HTTP::Client?) : Nil
        client.try &.close
      end
    end
  end
end
