module Hotdish
  class LocalHost < Host
    class SnapshotDelete
      def initialize(@host : LocalHost)
      end

      def delete_snapshot(name : String, snapshot : String, reporter : Jobs::Reporter) : Nil
        entries = SnapshotStore.new.snapshot_entries(name)
        index = SnapshotStore.new.snapshot_index(entries, name, snapshot)
        entry = entries[index]
        raise Error.new("#{snapshot} has no disk overlay to merge") if entry.disks.empty?
        layers = entry.disks.keys.map { |target| SnapshotStore.new.snapshot_layer(entries, index, target, name) }
        Backups::Checkpoints.invalidate(name, "a snapshot is being deleted", reporter)
        up = @host.inventory.domain_up?(name)
        layers.each do |layer|
          if layers.size > 1 && !SnapshotStore.new.layer_in_use?(name, layer, up)
            reporter.log("#{File.basename(layer.overlay)} is already merged, skipping it")
            next
          end
          if up
            merge_running(name, layer.target, layer.below, layer.overlay, layer.above, reporter)
          else
            merge_stopped(name, layer.target, layer.below, layer.overlay, layer.above, reporter)
          end
        end
        SnapshotStore.new.drop_snapshot_metadata(name, snapshot)
        layers.each { |layer| SnapshotLayers.new(@host).remove_overlay(layer.overlay, layer.base) }
        reporter.log("deleted snapshot #{snapshot}")
      end

      private def merge_running(name : String, target : String, below : String, overlay : String, above : String?, reporter : Jobs::Reporter) : Nil
        reporter.phase("merging #{File.basename(overlay)} into the disk")
        if above
          run_block_commit(name, target, below, overlay, false, reporter)
          chain = Parsers::DiskXml.chain(Virsh.run!(["dumpxml", name], timeout: Virsh::QUICK).stdout, target)
          raise Error.new("the merge finished but the disk chain libvirt shows for #{target} on #{name} doesn't include #{File.basename(above)}, so nothing was deleted") unless chain.includes?(above)
          raise Error.new("the merge finished but #{File.basename(above)} still points at #{File.basename(overlay)}, so nothing was deleted") if chain.includes?(overlay)
        else
          run_block_commit(name, target, below, nil, true, reporter)
          rows = Parsers::Domblklist.parse(Virsh.run!(["domblklist", name, "--details"], timeout: Virsh::QUICK).stdout)
          active = rows.find { |row| row.target == target }.try(&.source)
          raise Error.new("the merge finished but #{name} is still running from #{active || "an unknown file"}, so nothing was deleted") unless active == below
          SnapshotLayers.new(@host).repoint_disk(name, target, below)
        end
      end

      private def run_block_commit(name : String, target : String, base : String, top : String?, active : Bool, reporter : Jobs::Reporter) : Nil
        args = ["blockcommit", name, target, "--base", base]
        args += ["--top", top] if top
        args << "--active" if active
        Virsh.run!(args, timeout: Virsh::DEFAULT_TIMEOUT)
        begin
          wait_for_block_job(name, target, active, reporter)
        rescue error
          Virsh.run(["blockjob", name, target, "--abort"], timeout: Virsh::QUICK)
          raise error
        end
      end

      private def wait_for_block_job(name : String, target : String, active : Bool, reporter : Jobs::Reporter) : Nil
        started = Time.instant
        pivots = 0
        loop do
          reporter.check_cancelled!
          raise Error.new("Hot Dish is shutting down") if Runtime.stopping?
          raise Error.new("the merge on #{name} didn't finish in #{BLOCK_JOB_TIMEOUT.total_hours.to_i} hours") if Time.instant - started >= BLOCK_JOB_TIMEOUT
          polled = Virsh.run!(["blockjob", name, target, "--info"], timeout: Virsh::QUICK)
          info = polled.stdout + polled.stderr
          if Parsers::BlockJob.none?(info)
            raise Error.new("the merge on #{name} stopped before it finished") if active
            reporter.progress("merging", 100.0)
            return
          end
          percent = Parsers::BlockJob.percent(info)
          percent.try { |value| reporter.progress("merging", value.to_f) }
          if active && percent == 100
            pivot = Virsh.run(["blockjob", name, target, "--pivot"], timeout: Virsh::DEFAULT_TIMEOUT)
            return if pivot.success?
            pivots += 1
            raise Virsh.failure(pivot) unless PIVOT_RETRY_PATTERN.matches?(pivot.stderr) && pivots < PIVOT_RETRIES
          end
          sleep @host.block_poll_interval
        end
      end

      private def merge_stopped(name : String, target : String, below : String, overlay : String, above : String?, reporter : Jobs::Reporter) : Nil
        reporter.phase("merging #{File.basename(overlay)} into the disk")
        @host.disk_settler.reclaim_disks(name)
        @host.disk_settler.need_writable!(name, below, "deleting this snapshot")
        Shell.run!("qemu-img", ["commit", "-d", "-f", OVERLAY_FORMAT, "-b", below, overlay], timeout: COMMIT_TIMEOUT)
        if above
          format = Parsers::ImageInfo.format(Shell.run!("qemu-img", ["info", "--force-share", "--output=json", below], timeout: IMAGE_TIMEOUT).stdout)
          Shell.run!("qemu-img", ["rebase", "-u", "-f", OVERLAY_FORMAT, "-F", format, "-b", below, above], timeout: IMAGE_TIMEOUT)
          top = Parsers::DiskXml.source(Virsh.run!(["dumpxml", "--inactive", name], timeout: Virsh::QUICK).stdout, target)
          top.try { |path| SnapshotLayers.new(@host).repoint_disk(name, target, path) }
        else
          SnapshotLayers.new(@host).repoint_disk(name, target, below)
        end
      end
    end
  end
end
