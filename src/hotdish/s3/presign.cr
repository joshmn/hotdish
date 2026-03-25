require "awscr-s3"
require "../host/types"
require "./endpoint"
require "./error"

module Hotdish
  module S3
    module Presign
      MIN_TTL   = 6.hours
      MAX_TTL   = 7.days
      SLOW_RATE = 2_i64 * 1024 * 1024

      def self.ttl_for(size_bytes : Int64) : Time::Span
        extra = ({size_bytes, 0_i64}.max // SLOW_RATE).seconds
        {MIN_TTL + extra, MAX_TTL}.min
      end

      def self.url(target : HostTypes::S3Target, key : String, ttl : Time::Span) : String
        resolved = Endpoint.resolve(target)
        uri = resolved.uri
        host = uri.host.not_nil!
        host = "[#{host}]" if host.includes?(':') && !host.starts_with?('[')
        if (port = uri.port) && port != (uri.scheme == "https" ? 443 : 80)
          host += ":#{port}"
        end
        path = resolved.virtual_host ? "/#{key.lstrip('/')}" : "/#{target.bucket}/#{key.lstrip('/')}"
        request = HTTP::Request.new("GET", path, HTTP::Headers{"Host" => host}, "UNSIGNED-PAYLOAD")
        request.query_params.add("X-Amz-Expires", ttl.total_seconds.to_i.to_s)
        signer = Awscr::Signer::Signers::V4.new("s3", target.region, target.access_key, target.secret_key)
        signer.presign(request)
        "#{uri.scheme}://#{host}#{request.resource}"
      end

      def self.restore_urls(target : HostTypes::S3Target, prefix : String, names : Enumerable(String), ttl : Time::Span, now : Time = Time.utc) : HostTypes::RestoreUrls
        objects = {} of String => String
        names.each { |name| objects[name] = url(target, prefix + name, ttl) }
        HostTypes::RestoreUrls.new(objects, (now + ttl).to_unix)
      end
    end
  end
end
