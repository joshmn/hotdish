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
      snapshot_entries(name).map { |entry| snapshot_info(entry) }
    end

    def create_snapshot(name : String, snapshot : String, description : String) : HostTypes::SnapshotInfo
      check_snapshot_name!(snapshot)
      raise Error.new(RescueState.refusal(name, "taking snapshots")) if RescueState.active?(name)
      settle_disks(name)
      entries = snapshot_entries(name)
      raise Error.new("#{name} already has a snapshot called #{snapshot}") if entries.any? { |entry| entry.name == snapshot }
      rows = Parsers::Domblklist.parse(Virsh.run!(["domblklist", name, "--details"], timeout: Virsh::QUICK).stdout)
      primary = primary_row(rows, name)
      disks = [primary] + rows.select { |row| row.device == "disk" && row.source && row.target != primary.target }
      overlays = {} of String => String
      disks.each do |row|
        base = snapshot_base(entries, row.target) || row.source || raise Error.new("couldn't find the disk file of #{name}")
        overlay = "#{DiskPlaces.home(name, base)}.#{snapshot}"
        raise Error.new("#{overlay} already exists, so the snapshot can't be taken. Delete that file first") if File.exists?(overlay)
        overlays[row.target] = overlay
      end
      Backups::Checkpoints.invalidate(name, "a snapshot is being taken")
      up = domain_up?(name)
      quiesce = up && agent.ping(name)
      result = run_snapshot_create(name, snapshot, description, rows, overlays, up, quiesce)
      if !result.success? && quiesce && quiesce_failure?(result.stderr)
        Log.warn { "couldn't freeze the filesystem of #{name}, taking the snapshot without it" }
        overlays.each_value { |path| File.delete?(path) }
        result = run_snapshot_create(name, snapshot, description, rows, overlays, up, false)
      end
      raise Virsh.failure(result) unless result.success?
      snapshot_info(Parsers::SnapshotXml.parse(Virsh.run!(["snapshot-dumpxml", name, snapshot], timeout: Virsh::QUICK).stdout))
    end

    def revert_snapshot(name : String, snapshot : String, reporter : Jobs::Reporter) : Nil
      entries = snapshot_entries(name)
      index = snapshot_index(entries, name, snapshot)
      entry = entries[index]
      raise Error.new("#{snapshot} has no disk overlay to roll back to") if entry.disks.empty?
      layers = entry.disks.keys.map { |target| snapshot_layer(entries, index, target, name) }
      layers.each do |layer|
        raise Error.new("#{layer.below} is missing, so #{name} wasn't rolled back to #{snapshot}") unless File.exists?(layer.below)
      end
      Backups::Checkpoints.invalidate(name, "a snapshot is being rolled back", reporter)
      was_up = domain_up?(name)
      fresh = layers.map { |layer| "#{layer.overlay}#{REVERT_SUFFIX}" }
      reporter.check_cancelled!
      if was_up
        reporter.phase("stopping #{name}")
        ignoring_not_running(Virsh.run(["destroy", name]))
      end
      reporter.phase(layers.size > 1 ? "putting the disks back" : "putting the disk back")
      begin
        reclaim_disks(name)
        layers.each_with_index do |layer, position|
          File.delete?(fresh[position])
          create_overlay(layer.below, fresh[position])
          repoint_disk(name, layer.target, layer.overlay)
        end
      rescue error
        fresh.each { |path| File.delete?(path) }
        restart_after_failure(name, was_up, reporter)
        raise error
      end
      layers.each_with_index do |layer, position|
        ([layer.overlay] + layer.newer).each { |path| remove_overlay(path, layer.base) }
        File.rename(fresh[position], layer.overlay)
      end
      entries[(index + 1)..].reverse_each { |item| drop_snapshot_metadata(name, item.name) }
      if was_up
        reporter.phase("starting #{name}")
        Virsh.run!(["start", name])
      end
      reporter.log("#{name} is back to #{snapshot}")
    end

    def delete_snapshot(name : String, snapshot : String, reporter : Jobs::Reporter) : Nil
      entries = snapshot_entries(name)
      index = snapshot_index(entries, name, snapshot)
      entry = entries[index]
      raise Error.new("#{snapshot} has no disk overlay to merge") if entry.disks.empty?
      layers = entry.disks.keys.map { |target| snapshot_layer(entries, index, target, name) }
      Backups::Checkpoints.invalidate(name, "a snapshot is being deleted", reporter)
      up = domain_up?(name)
      layers.each do |layer|
        if layers.size > 1 && !layer_in_use?(name, layer, up)
          reporter.log("#{File.basename(layer.overlay)} is already merged, skipping it")
          next
        end
        if up
          merge_running(name, layer.target, layer.below, layer.overlay, layer.above, reporter)
        else
          merge_stopped(name, layer.target, layer.below, layer.overlay, layer.above, reporter)
        end
      end
      drop_snapshot_metadata(name, snapshot)
      layers.each { |layer| remove_overlay(layer.overlay, layer.base) }
      reporter.log("deleted snapshot #{snapshot}")
    end

    private def layer_in_use?(name : String, layer : SnapshotLayer, up : Bool) : Bool
      return true unless up
      known = Parsers::DiskXml.chain(Virsh.run!(["dumpxml", name], timeout: Virsh::QUICK).stdout, layer.target)
      known.size < 2 || known.includes?(layer.overlay)
    end

    record SnapshotLayer, target : String, overlay : String, base : String, below : String, above : String?, newer : Array(String)

    private def snapshot_layer(entries : Array(Parsers::SnapshotXml::Entry), index : Int32, target : String, name : String) : SnapshotLayer
      entry = entries[index]
      overlay = entry.disks[target]
      chain = entries.select(&.disks.has_key?(target))
      position = chain.index { |item| item.name == entry.name } || raise Error.new("couldn't work out the disk chain of #{name}")
      base = snapshot_base(entries, target) || raise Error.new("couldn't work out the disk chain of #{name}")
      below = position > 0 ? chain[position - 1].disks[target] : DiskPlaces.path(name, base)
      above = chain[position + 1]?.try(&.disks[target])
      newer = chain[(position + 1)..].map(&.disks[target])
      SnapshotLayer.new(target, overlay, base, below, above, newer)
    end

    private def snapshot_entries(name : String) : Array(Parsers::SnapshotXml::Entry)
      raise Error.new("#{name} isn't a valid VM name") unless Virsh::NAME_PATTERN.matches?(name)
      listed = Virsh.run(["snapshot-list", name, "--name", "--topological"], timeout: Virsh::QUICK)
      raise Virsh.failure(listed) unless listed.success?
      Parsers::SnapshotXml.names(listed.stdout).select { |snapshot| SNAPSHOT_NAME.matches?(snapshot) }.map do |snapshot|
        Parsers::SnapshotXml.parse(Virsh.run!(["snapshot-dumpxml", name, snapshot], timeout: Virsh::QUICK).stdout)
      end
    end

    private def snapshot_info(entry : Parsers::SnapshotXml::Entry) : HostTypes::SnapshotInfo
      bytes = entry.disks.values.sum(0_i64) { |path| File.info?(path).try(&.size) || 0_i64 }
      HostTypes::SnapshotInfo.new(entry.name, entry.description, entry.created_at, Parsers::SnapshotXml.domain_state(entry.state), bytes.to_i64)
    end

    private def check_snapshot_name!(snapshot : String) : Nil
      raise Error.new("#{snapshot} isn't a snapshot name Hot Dish makes") unless SNAPSHOT_NAME.matches?(snapshot)
    end

    private def snapshot_index(entries : Array(Parsers::SnapshotXml::Entry), name : String, snapshot : String) : Int32
      check_snapshot_name!(snapshot)
      entries.index { |entry| entry.name == snapshot } || raise NotFound.new("#{name} has no snapshot called #{snapshot}")
    end

    private def snapshot_base(entries : Array(Parsers::SnapshotXml::Entry), target : String) : String?
      first = entries.find(&.disks.has_key?(target)) || return
      overlay = first.disks[target]
      suffix = ".#{first.name}"
      raise Error.new("#{overlay} doesn't look like a Hot Dish snapshot file") unless overlay.ends_with?(suffix)
      overlay.rchop(suffix)
    end

    private def primary_row(rows : Array(Parsers::Domblklist::Row), name : String) : Parsers::Domblklist::Row
      disks = rows.select { |row| row.device == "disk" }
      disks.find { |row| row.source == Paths.disk(name) } || disks.first? || raise Error.new("#{name} has no disk to snapshot")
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

    private def create_overlay(backing : String, path : String) : Nil
      format = Parsers::ImageInfo.format(Shell.run!("qemu-img", ["info", "--force-share", "--output=json", backing], timeout: IMAGE_TIMEOUT).stdout)
      Shell.run!("qemu-img", ["create", "-f", OVERLAY_FORMAT, "-b", backing, "-F", format, path], timeout: IMAGE_TIMEOUT)
    end

    private def repoint_disk(name : String, target : String, path : String) : Nil
      xml = Virsh.run!(["dumpxml", "--inactive", name], timeout: Virsh::QUICK).stdout
      return if Parsers::DiskXml.source(xml, target) == path && !Parsers::DiskXml.backing?(xml, target)
      updated = Parsers::DiskXml.with_source(xml, target, path) || raise Error.new("#{name} has no disk #{target} to point at #{path}")
      Virsh.run!(["define", "/dev/stdin"], input: updated, timeout: Virsh::QUICK)
    end

    private def remove_overlay(path : String, base : String) : Nil
      unless path.starts_with?("#{base}.")
        Log.warn { "leaving #{path} alone, it isn't next to #{base}" }
        return
      end
      File.delete?(path)
      disk_inventory.invalidate(path)
    end

    private def drop_snapshot_metadata(name : String, snapshot : String) : Nil
      result = Virsh.run(["snapshot-delete", name, snapshot, "--metadata"], timeout: Virsh::QUICK)
      return if result.success? || result.stderr.includes?("no domain snapshot") || result.stderr.includes?("not found")
      raise Virsh.failure(result)
    end

    private def reclaim_disks(name : String) : Nil
      DiskOwner.reclaim(name)
    rescue error : DiskOwner::Error
      raise Error.new(error.message)
    end

    private def restart_after_failure(name : String, was_up : Bool, reporter : Jobs::Reporter) : Nil
      return unless was_up
      started = Virsh.run(["start", name])
      reporter.log("couldn't start #{name} again: #{started.stderr.strip}") unless started.success?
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
        repoint_disk(name, target, below)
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
        sleep block_poll_interval
      end
    end

    private def merge_stopped(name : String, target : String, below : String, overlay : String, above : String?, reporter : Jobs::Reporter) : Nil
      reporter.phase("merging #{File.basename(overlay)} into the disk")
      reclaim_disks(name)
      need_writable!(name, below, "deleting this snapshot")
      Shell.run!("qemu-img", ["commit", "-d", "-f", OVERLAY_FORMAT, "-b", below, overlay], timeout: COMMIT_TIMEOUT)
      if above
        format = Parsers::ImageInfo.format(Shell.run!("qemu-img", ["info", "--force-share", "--output=json", below], timeout: IMAGE_TIMEOUT).stdout)
        Shell.run!("qemu-img", ["rebase", "-u", "-f", OVERLAY_FORMAT, "-F", format, "-b", below, above], timeout: IMAGE_TIMEOUT)
        top = Parsers::DiskXml.source(Virsh.run!(["dumpxml", "--inactive", name], timeout: Virsh::QUICK).stdout, target)
        top.try { |path| repoint_disk(name, target, path) }
      else
        repoint_disk(name, target, below)
      end
    end
  end
end
