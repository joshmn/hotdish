require "../host"
require "./fake_domain"

module Hotdish
  class FakeHost < Host
    SNAPSHOT_NAME = /\Ahd-\d{8}T\d{6}Z\z/

    property snapshot_error : String? = nil
    getter snapshot_calls = [] of String

    def list_snapshots(name : String) : Array(HostTypes::SnapshotInfo)
      domain = fetch(name)
      @fake.mutex.synchronize { domain.snapshots.dup }
    end

    def create_snapshot(name : String, snapshot : String, description : String) : HostTypes::SnapshotInfo
      domain = fetch(name)
      raise Error.new("#{snapshot} isn't a snapshot name Hot Dish makes") unless SNAPSHOT_NAME.matches?(snapshot)
      raise Error.new(RescueState.refusal(name, "taking snapshots")) if rescue?(name)
      fail_snapshots!
      forget_checkpoint(name)
      nap(0.3)
      info = HostTypes::SnapshotInfo.new(snapshot, description, Time.utc.to_unix, domain.up? ? "running" : "shutoff", 0_i64)
      @fake.mutex.synchronize do
        raise Error.new("#{name} already has a snapshot called #{snapshot}") if domain.snapshots.any? { |existing| existing.name == snapshot }
        domain.snapshots << info
        @snapshot_calls << "create #{name} #{snapshot}"
      end
      info
    end

    def revert_snapshot(name : String, snapshot : String, reporter : Jobs::Reporter) : Nil
      domain = fetch(name)
      index = snapshot_index(domain, name, snapshot)
      fail_snapshots!
      forget_checkpoint(name)
      was_up = domain.up?
      if was_up
        reporter.phase("stopping #{name}")
        domain.state = HostTypes::DomainState::ShutOff
        nap(0.3)
      end
      reporter.phase("putting the disk back")
      nap(0.5)
      reporter.check_cancelled!
      @fake.mutex.synchronize do
        domain.snapshots.delete_at((index + 1)..)
        @snapshot_calls << "revert #{name} #{snapshot}"
      end
      if was_up
        reporter.phase("starting #{name}")
        domain.state = HostTypes::DomainState::Running
        domain.console << "[    0.000000] Booting Linux on physical CPU 0x0000000000 [0x413fd0c1]\r\n"
      end
      reporter.log("#{name} is back to #{snapshot}")
    end

    def delete_snapshot(name : String, snapshot : String, reporter : Jobs::Reporter) : Nil
      domain = fetch(name)
      index = snapshot_index(domain, name, snapshot)
      fail_snapshots!
      forget_checkpoint(name)
      reporter.phase("merging #{snapshot} into the disk")
      nap(0.4)
      reporter.progress("merging", 100.0)
      @fake.mutex.synchronize do
        removed = domain.snapshots.delete_at(index)
        if index > 0
          below = domain.snapshots[index - 1]
          domain.snapshots[index - 1] = below.copy_with(disk_bytes: below.disk_bytes + removed.disk_bytes)
        end
        @snapshot_calls << "delete #{name} #{snapshot}"
      end
      reporter.log("deleted snapshot #{snapshot}")
    end

    def snapshots(name : String) : Array(HostTypes::SnapshotInfo)
      @fake.mutex.synchronize { @fake.domains[name]?.try(&.snapshots.dup) || [] of HostTypes::SnapshotInfo }
    end

    def add_snapshot(name : String, snapshot : String, description : String = "", created_at : Int64 = Time.utc.to_unix, disk_bytes : Int64 = 0_i64) : HostTypes::SnapshotInfo
      domain = fetch(name)
      info = HostTypes::SnapshotInfo.new(snapshot, description, created_at, domain.up? ? "running" : "shutoff", disk_bytes)
      @fake.mutex.synchronize { domain.snapshots << info }
      info
    end

    private def fail_snapshots! : Nil
      message = @snapshot_error
      raise Error.new(message) if message
    end

    private def snapshot_index(domain : FakeDomain, name : String, snapshot : String) : Int32
      raise Error.new("#{snapshot} isn't a snapshot name Hot Dish makes") unless SNAPSHOT_NAME.matches?(snapshot)
      @fake.mutex.synchronize { domain.snapshots.index { |existing| existing.name == snapshot } } || raise NotFound.new("#{name} has no snapshot called #{snapshot}")
    end
  end
end
