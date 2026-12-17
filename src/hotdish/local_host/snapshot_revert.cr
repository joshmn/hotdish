module Hotdish
  class LocalHost < Host
    class SnapshotRevert
      def initialize(@host : LocalHost)
      end

      def revert_snapshot(name : String, snapshot : String, reporter : Jobs::Reporter) : Nil
        entries = SnapshotStore.new.snapshot_entries(name)
        index = SnapshotStore.new.snapshot_index(entries, name, snapshot)
        entry = entries[index]
        raise Error.new("#{snapshot} has no disk overlay to roll back to") if entry.disks.empty?
        layers = entry.disks.keys.map { |target| SnapshotStore.new.snapshot_layer(entries, index, target, name) }
        layers.each do |layer|
          raise Error.new("#{layer.below} is missing, so #{name} wasn't rolled back to #{snapshot}") unless File.exists?(layer.below)
        end
        Backups::Checkpoints.invalidate(name, "a snapshot is being rolled back", reporter)
        was_up = @host.inventory.domain_up?(name)
        fresh = layers.map { |layer| "#{layer.overlay}#{REVERT_SUFFIX}" }
        reporter.check_cancelled!
        if was_up
          reporter.phase("stopping #{name}")
          Virsh.ignoring_not_running(Virsh.run(["destroy", name]))
        end
        reporter.phase(layers.size > 1 ? "putting the disks back" : "putting the disk back")
        begin
          @host.disk_settler.reclaim_disks(name)
          layers.each_with_index do |layer, position|
            File.delete?(fresh[position])
            SnapshotLayers.new(@host).create_overlay(layer.below, fresh[position])
            SnapshotLayers.new(@host).repoint_disk(name, layer.target, layer.overlay)
          end
        rescue error
          fresh.each { |path| File.delete?(path) }
          restart_after_failure(name, was_up, reporter)
          raise error
        end
        layers.each_with_index do |layer, position|
          ([layer.overlay] + layer.newer).each { |path| SnapshotLayers.new(@host).remove_overlay(path, layer.base) }
          File.rename(fresh[position], layer.overlay)
        end
        entries[(index + 1)..].reverse_each { |item| SnapshotStore.new.drop_snapshot_metadata(name, item.name) }
        if was_up
          reporter.phase("starting #{name}")
          Virsh.run!(["start", name])
        end
        reporter.log("#{name} is back to #{snapshot}")
      end

      private def restart_after_failure(name : String, was_up : Bool, reporter : Jobs::Reporter) : Nil
        return unless was_up
        started = Virsh.run(["start", name])
        reporter.log("couldn't start #{name} again: #{started.stderr.strip}") unless started.success?
      end
    end
  end
end
