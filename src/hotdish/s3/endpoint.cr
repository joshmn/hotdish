require "uri"
require "socket"
require "awscr-s3"
require "../host/types"

module Hotdish
  module S3
    class Error < Exception
    end

    class Cancelled < Error
      def initialize
        super("upload cancelled")
      end
    end

    record Resolved, uri : URI, virtual_host : Bool

    module Endpoint
      def self.resolve(target : HostTypes::S3Target) : Resolved
        raw = target.endpoint.strip
        raw = "https://s3.#{target.region}.amazonaws.com" if raw.empty?
        raw = "https://#{raw}" unless raw.includes?("://")
        uri = URI.parse(raw.rstrip('/'))
        host = uri.host || raise Error.new("s3 endpoint #{target.endpoint.inspect} has no host")
        virtual = !target.path_style && !address_host?(host)
        return Resolved.new(uri, false) unless virtual
        bucket_uri = uri.dup
        bucket_uri.host = "#{target.bucket}.#{host}"
        Resolved.new(bucket_uri, true)
      end

      def self.address_host?(host : String) : Bool
        return true if host == "localhost" || host.ends_with?(".localhost")
        return true if host.includes?(':')
        host.matches?(/\A\d{1,3}(\.\d{1,3}){3}\z/)
      end

      def self.strip_bucket(path : String, bucket : String) : String
        prefix = "/#{bucket}"
        return path unless path == prefix || path.starts_with?("#{prefix}/")
        rest = path[prefix.size..]
        rest.empty? ? "/" : rest
      end
    end

    class ClientFactory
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

      def release(client : HTTP::Client?)
        client.try &.close
      end
    end
  end
end
