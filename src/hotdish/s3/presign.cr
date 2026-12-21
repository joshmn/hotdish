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

      def self.ttl_for(size_bytes : Int64, download_kib : Int32 = 0) : Time::Span
        rate = download_kib > 0 ? {SLOW_RATE, download_kib * 1024_i64}.min : SLOW_RATE
        extra = {({size_bytes, 0_i64}.max // rate), MAX_TTL.total_seconds.to_i64}.min.seconds
        {MIN_TTL + extra, MAX_TTL}.min
      end

      def self.url(target : HostTypes::S3Target, key : String, ttl : Time::Span) : String
        resolved = Endpoint.resolve(target)
        presigner = Awscr::S3::Presigner.new(target.access_key, target.secret_key, Endpoint.base(target), target.region)
        presigner.presigned_url(target.bucket, key, method: :get, expires: ttl.total_seconds.to_i, force_path_style: !resolved.virtual_host)
      end

      def self.restore_urls(target : HostTypes::S3Target, prefix : String, names : Enumerable(String), ttl : Time::Span, now : Time = Time.utc) : HostTypes::RestoreUrls
        objects = {} of String => String
        names.each { |name| objects[name] = url(target, prefix + name, ttl) }
        HostTypes::RestoreUrls.new(objects, (now + ttl).to_unix)
      end
    end
  end
end
