require "awscr-s3"
require "./endpoint"

module Hotdish
  module S3
    class ClientFactory < Awscr::S3::HttpClientFactory
      def initialize(@bucket : String, @virtual_host : Bool, @read_timeout : Time::Span = 5.minutes)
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
