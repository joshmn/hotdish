require "digest/sha256"
require "../core"
require "./client"
require "./presign"
require "./url_reader"

module Hotdish
  module S3
    DEFAULT_REGION = "us-east-1"

    def self.target? : HostTypes::S3Target?
      bucket = Settings.string("s3.bucket").strip
      access_key = Settings.secret("s3.access_key")
      secret_key = Settings.secret("s3.secret_key")
      return nil if bucket.empty? || access_key.nil? || access_key.empty? || secret_key.nil? || secret_key.empty?
      HostTypes::S3Target.new(
        endpoint: Settings.string("s3.endpoint").strip,
        region: Settings.string("s3.region").strip.presence || DEFAULT_REGION,
        bucket: bucket,
        prefix: normalize_prefix(Settings.string("s3.prefix")),
        access_key: access_key,
        secret_key: secret_key,
        path_style: Settings.bool("s3.path_style")
      )
    end

    def self.normalize_prefix(prefix : String) : String
      prefix.strip.strip('/')
    end

    def self.join(*parts : String) : String
      parts.map { |part| part.strip('/') }.reject(&.empty?).join("/")
    end

    def self.test : String
      target = target? || raise Error.new("S3 isn't set up yet. Add the bucket, access key and secret key under Settings, Integrations, S3 backups first")
      client = Client.new(target)
      key = join(target.prefix, "_hotdish", "test-#{Random::Secure.hex(6)}")
      payload = "hotdish s3 test #{Time.utc.to_rfc3339}"
      written = false
      begin
        client.put(key, payload)
        written = true
        read = client.get(key)
        raise Error.new("wrote #{key} but read back different data") unless read == payload
      ensure
        client.delete(key) if written
      end
      "wrote, read back and deleted #{payload.bytesize} bytes at #{key} in bucket #{target.bucket} using #{client.style} addressing"
    end
  end
end
