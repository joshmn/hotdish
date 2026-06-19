require "./backups"
require "./unavailable"

module Hotdish
  module Backups
    module S3Targets
      def self.for_host?(host_id : Int64) : HostTypes::S3Target?
        base = S3.target?
        return nil unless base
        access, secret, prefix = custom(host_id)
        return base unless access && secret
        HostTypes::S3Target.new(base.endpoint, base.region, base.bucket, prefix.try { |value| S3.normalize_prefix(value).presence } || base.prefix, access, secret, base.path_style)
      end

      def self.for_host(host_id : Int64) : HostTypes::S3Target
        for_host?(host_id) || raise Unavailable.new("S3 isn't set up yet. Add the bucket and keys under Settings, Integrations, S3 backups first")
      end

      def self.custom?(host_id : Int64) : Bool
        access, secret, _ = stored(host_id)
        !access.nil? && !secret.nil?
      end

      def self.configured?(host_id : Int64) : Bool
        !for_host?(host_id).nil?
      end

      def self.all_hosts : Hash(Int64, HostTypes::S3Target)
        found = {} of Int64 => HostTypes::S3Target
        Hotdish.db.reader.query_all("SELECT id FROM hosts ORDER BY id", as: Int64).each do |id|
          for_host?(id).try { |target| found[id] = target }
        end
        found
      end

      private def self.custom(host_id : Int64) : {String?, String?, String?}
        access, secret, prefix = stored(host_id)
        return {nil, nil, nil} unless access && secret
        {Hotdish.secret_box.decrypt(access), Hotdish.secret_box.decrypt(secret), prefix}
      rescue SecretBox::Error
        raise Unavailable.new("can't decrypt the S3 keys stored for host #{host_id}, enter them again")
      end

      private def self.stored(host_id : Int64) : {String?, String?, String?}
        Hotdish.db.reader.query_one?("SELECT s3_access_key, s3_secret_key, s3_prefix FROM hosts WHERE id = ?", host_id, as: {String?, String?, String?}) || {nil, nil, nil}
      end
    end
  end
end
