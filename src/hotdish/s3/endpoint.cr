require "uri"
require "socket"
require "../host/types"
require "./error"
require "./resolved"

module Hotdish
  module S3
    module Endpoint
      def self.base(target : HostTypes::S3Target) : URI
        raw = target.endpoint.strip
        raw = "https://s3.#{target.region}.amazonaws.com" if raw.empty?
        raw = "https://#{raw}" unless raw.includes?("://")
        uri = URI.parse(raw.rstrip('/'))
        uri.host || raise Error.new("s3 endpoint #{target.endpoint.inspect} has no host")
        uri
      end

      def self.resolve(target : HostTypes::S3Target) : Resolved
        uri = base(target)
        host = uri.host.not_nil!
        virtual = !target.path_style && !address_host?(host) && !target.bucket.includes?('.')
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
  end
end
