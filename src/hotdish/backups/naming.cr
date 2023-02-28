require "./backups"

module Hotdish
  module Backups
    module Naming
      TIMESTAMP_FORMAT  = "%Y%m%dT%H%M%SZ"
      TIMESTAMP_PATTERN = /\d{8}T\d{6}Z/
      DISK_OBJECT       = "disk.qcow2.zst.age"
      DOMAIN_OBJECT     = "domain.xml"
      MANIFEST_OBJECT   = "manifest.json"

      def self.timestamp(time : Time) : String
        time.to_utc.to_s(TIMESTAMP_FORMAT)
      end

      def self.parse_timestamp(text : String) : Time?
        Time.parse_utc(text, TIMESTAMP_FORMAT)
      rescue Time::Format::Error
        nil
      end

      def self.object_prefix(base : String, vm_name : String, time : Time) : String
        "#{S3.join(base, vm_name, timestamp(time))}/"
      end

      def self.valid_prefix?(prefix : String) : Bool
        prefix.matches?(/(\A|\/)[^\/]+\/#{TIMESTAMP_PATTERN}\/\z/)
      end

      def self.db_prefix(base : String) : String
        "#{S3.join(base, "_hotdish", "db")}/"
      end

      def self.db_key(base : String, time : Time) : String
        "#{db_prefix(base)}#{timestamp(time)}.db.zst.age"
      end

      def self.db_local_name(time : Time) : String
        "hotdish-#{timestamp(time)}.db"
      end

      def self.drill_name(vm_name : String, time : Time) : String
        "drill-#{vm_name}-#{time.to_utc.to_s("%Y%m%d")}"
      end

      def self.scratch_file(vm_name : String, time : Time) : String
        File.join(Paths.scratch, "#{vm_name}-#{timestamp(time)}.qcow2")
      end
    end
  end
end
