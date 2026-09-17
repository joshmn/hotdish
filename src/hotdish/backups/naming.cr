require "./backups"

module Hotdish
  module Backups
    module Naming
      TIMESTAMP_FORMAT  = "%Y%m%dT%H%M%SZ"
      TIMESTAMP_PATTERN = /\d{8}T\d{6}Z/
      DISK_OBJECT       = "disk.qcow2.zst.age"
      DOMAIN_OBJECT     = "domain.xml"
      MANIFEST_OBJECT   = "manifest.json"
      RESTORE_OBJECTS   = [MANIFEST_OBJECT, DOMAIN_OBJECT, DISK_OBJECT]
      CHECKPOINT_PREFIX = "hotdish-"
      CHECKPOINT_NAME   = /\Ahotdish-#{TIMESTAMP_PATTERN}-\d+\z/

      DATA_DISK_OBJECT = /\Adisk-[a-z][a-z0-9]{0,11}\.qcow2\.zst\.age\z/

      def self.data_disk_object(name : String) : String
        "disk-#{name}.qcow2.zst.age"
      end

      def self.data_disk_scratch(vm_name : String, time : Time, disk_name : String) : String
        File.join(Paths.scratch, "#{vm_name}-#{timestamp(time)}-#{disk_name}.qcow2")
      end

      def self.timestamp(time : Time) : String
        time.to_utc.to_s(TIMESTAMP_FORMAT)
      end

      def self.parse_timestamp(text : String) : Time?
        Time.parse_utc(text, TIMESTAMP_FORMAT)
      rescue Time::Format::Error
        nil
      end

      def self.object_prefix(base : String, vm_name : String, time : Time, backup_id : Int64) : String
        "#{S3.join(base, vm_name, "#{timestamp(time)}-#{backup_id}")}/"
      end

      def self.valid_prefix?(prefix : String) : Bool
        return false if prefix.split('/').any? { |part| part == ".." || part == "." }
        prefix.matches?(/(\A|\/)[^\/]+\/#{TIMESTAMP_PATTERN}-\d+\/\z/)
      end

      def self.prefix_timestamp(prefix : String) : Time?
        stamp = prefix[/(#{TIMESTAMP_PATTERN})-\d+\/\z/, 1]?
        stamp.try { |text| parse_timestamp(text) }
      end

      def self.checkpoint_name(prefix : String) : String
        tail = prefix[/(#{TIMESTAMP_PATTERN}-\d+)\/\z/, 1]? || raise Error.new("#{prefix.inspect} isn't a backup prefix")
        "#{CHECKPOINT_PREFIX}#{tail}"
      end

      def self.ours?(checkpoint : String) : Bool
        checkpoint.matches?(CHECKPOINT_NAME)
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
        "drill-#{vm_name[0, 48].rstrip('-')}-#{time.to_utc.to_s("%Y%m%d")}"
      end

      def self.scratch_file(vm_name : String, time : Time) : String
        File.join(Paths.scratch, "#{vm_name}-#{timestamp(time)}.qcow2")
      end
    end
  end
end
