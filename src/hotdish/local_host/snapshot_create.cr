module Hotdish
  class LocalHost < Host
    class SnapshotCreate
      def initialize(@host : LocalHost)
      end

      def create_snapshot(name : String, snapshot : String, description : String) : HostTypes::SnapshotInfo
        SnapshotStore.new.check_snapshot_name!(snapshot)
        raise Error.new(RescueState.refusal(name, "taking snapshots")) if RescueState.active?(name)
        @host.disk_settler.settle_disks(name)
        entries = SnapshotStore.new.snapshot_entries(name)
        raise Error.new("#{name} already has a snapshot called #{snapshot}") if entries.any? { |entry| entry.name == snapshot }
        rows = Parsers::Domblklist.parse(Virsh.run!(["domblklist", name, "--details"], timeout: Virsh::QUICK).stdout)
        primary = SnapshotStore.new.primary_row(rows, name)
        disks = [primary] + rows.select { |row| row.device == "disk" && row.source && row.target != primary.target }
        overlays = {} of String => String
        disks.each do |row|
          base = SnapshotStore.new.snapshot_base(entries, row.target) || row.source || raise Error.new("couldn't find the disk file of #{name}")
          overlay = "#{DiskPlaces.home(name, base)}.#{snapshot}"
          raise Error.new("#{overlay} already exists, so the snapshot can't be taken. Delete that file first") if File.exists?(overlay)
          overlays[row.target] = overlay
        end
        Backups::Checkpoints.invalidate(name, "a snapshot is being taken")
        up = @host.inventory.domain_up?(name)
        quiesce = up && @host.agent.ping(name)
        result = run_snapshot_create(name, snapshot, description, rows, overlays, up, quiesce)
        if !result.success? && quiesce && quiesce_failure?(result.stderr)
          Log.warn { "couldn't freeze the filesystem of #{name}, taking the snapshot without it" }
          overlays.each_value { |path| File.delete?(path) }
          result = run_snapshot_create(name, snapshot, description, rows, overlays, up, false)
        end
        raise Virsh.failure(result) unless result.success?
        SnapshotStore.new.snapshot_info(Parsers::SnapshotXml.parse(Virsh.run!(["snapshot-dumpxml", name, snapshot], timeout: Virsh::QUICK).stdout))
      end

      private def run_snapshot_create(name : String, snapshot : String, description : String, rows : Array(Parsers::Domblklist::Row), overlays : Hash(String, String), up : Bool, quiesce : Bool) : Shell::Result
        args = ["snapshot-create-as", name, "--name", snapshot]
        args += ["--description", description] unless description.empty?
        args << "--disk-only"
        args << "--atomic" if up
        args << "--quiesce" if quiesce
        overlays.each { |target, overlay| args += ["--diskspec", "#{target},file=#{overlay},snapshot=external,driver=#{OVERLAY_FORMAT}"] }
        rows.each { |row| args += ["--diskspec", "#{row.target},snapshot=no"] unless overlays.has_key?(row.target) }
        Virsh.run(args, timeout: SNAPSHOT_TIMEOUT)
      end

      private def quiesce_failure?(text : String) : Bool
        text.downcase.matches?(/quiesce|freeze|guest agent|agent/)
      end
    end
  end
end
