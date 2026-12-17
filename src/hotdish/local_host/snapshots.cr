require "./snapshot_store"
require "./snapshot_revert"
require "./snapshot_layers"
require "./snapshot_delete"
require "./snapshot_create"
require "./disk_settler"
require "../host"
require "../paths"
require "../shell"
require "../runtime"
require "../jobs/reporter"
require "../disk_owner"
require "./virsh"
require "./parsers"
require "../rescue_state"

module Hotdish
  class LocalHost < Host
    SNAPSHOT_NAME       = /\Ahd-\d{8}T\d{6}Z\z/
    SNAPSHOT_TIMEOUT    = 5.minutes
    IMAGE_TIMEOUT       = 2.minutes
    COMMIT_TIMEOUT      = 6.hours
    BLOCK_JOB_TIMEOUT   = 6.hours
    OVERLAY_FORMAT      = "qcow2"
    REVERT_SUFFIX       = ".revert"
    PIVOT_RETRIES       = 20
    PIVOT_RETRY_PATTERN = /not (ready|finished|complete)|still (running|active)/i

    property block_poll_interval : Time::Span = 2.seconds

    def list_snapshots(name : String) : Array(HostTypes::SnapshotInfo)
      SnapshotStore.new.list_snapshots(name)
    end

    def create_snapshot(name : String, snapshot : String, description : String) : HostTypes::SnapshotInfo
      SnapshotCreate.new(self).create_snapshot(name, snapshot, description)
    end

    def revert_snapshot(name : String, snapshot : String, reporter : Jobs::Reporter) : Nil
      SnapshotRevert.new(self).revert_snapshot(name, snapshot, reporter)
    end

    def delete_snapshot(name : String, snapshot : String, reporter : Jobs::Reporter) : Nil
      SnapshotDelete.new(self).delete_snapshot(name, snapshot, reporter)
    end

    record SnapshotLayer, target : String, overlay : String, base : String, below : String, above : String?, newer : Array(String)
  end
end
