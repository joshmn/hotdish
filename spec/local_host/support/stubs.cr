require "../../../src/hotdish/core"

module Hotdish
  module Backups
    module LocalPipeline
      class_property backup_calls = [] of HostTypes::BackupRequest
      class_property restore_calls = [] of HostTypes::RestoreRequest

      def self.backup(request : HostTypes::BackupRequest, reporter : Jobs::Reporter) : HostTypes::BackupResult
        backup_calls << request
        HostTypes::BackupResult.new(request.object_prefix, 10_i64, "0" * 64, 5_i64, "{}")
      end

      def self.restore(request : HostTypes::RestoreRequest, reporter : Jobs::Reporter) : Nil
        restore_calls << request
      end
    end
  end
end
