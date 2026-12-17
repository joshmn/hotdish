module Hotdish
  class LocalHost < Host
    class SnapshotStore
      def list_snapshots(name : String) : Array(HostTypes::SnapshotInfo)
        snapshot_entries(name).map { |entry| snapshot_info(entry) }
      end

      def layer_in_use?(name : String, layer : SnapshotLayer, up : Bool) : Bool
        return true unless up
        known = Parsers::DiskXml.chain(Virsh.run!(["dumpxml", name], timeout: Virsh::QUICK).stdout, layer.target)
        known.size < 2 || known.includes?(layer.overlay)
      end

      def snapshot_layer(entries : Array(Parsers::SnapshotXml::Entry), index : Int32, target : String, name : String) : SnapshotLayer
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

      def snapshot_entries(name : String) : Array(Parsers::SnapshotXml::Entry)
        raise Error.new("#{name} isn't a valid VM name") unless Virsh::NAME_PATTERN.matches?(name)
        listed = Virsh.run(["snapshot-list", name, "--name", "--topological"], timeout: Virsh::QUICK)
        raise Virsh.failure(listed) unless listed.success?
        Parsers::SnapshotXml.names(listed.stdout).select { |snapshot| SNAPSHOT_NAME.matches?(snapshot) }.map do |snapshot|
          Parsers::SnapshotXml.parse(Virsh.run!(["snapshot-dumpxml", name, snapshot], timeout: Virsh::QUICK).stdout)
        end
      end

      def snapshot_info(entry : Parsers::SnapshotXml::Entry) : HostTypes::SnapshotInfo
        bytes = entry.disks.values.sum(0_i64) { |path| File.info?(path).try(&.size) || 0_i64 }
        HostTypes::SnapshotInfo.new(entry.name, entry.description, entry.created_at, Parsers::SnapshotXml.domain_state(entry.state), bytes.to_i64)
      end

      def check_snapshot_name!(snapshot : String) : Nil
        raise Error.new("#{snapshot} isn't a snapshot name Hot Dish makes") unless SNAPSHOT_NAME.matches?(snapshot)
      end

      def snapshot_index(entries : Array(Parsers::SnapshotXml::Entry), name : String, snapshot : String) : Int32
        check_snapshot_name!(snapshot)
        entries.index { |entry| entry.name == snapshot } || raise NotFound.new("#{name} has no snapshot called #{snapshot}")
      end

      def snapshot_base(entries : Array(Parsers::SnapshotXml::Entry), target : String) : String?
        first = entries.find(&.disks.has_key?(target)) || return
        overlay = first.disks[target]
        suffix = ".#{first.name}"
        raise Error.new("#{overlay} doesn't look like a Hot Dish snapshot file") unless overlay.ends_with?(suffix)
        overlay.rchop(suffix)
      end

      def primary_row(rows : Array(Parsers::Domblklist::Row), name : String) : Parsers::Domblklist::Row
        disks = rows.select { |row| row.device == "disk" }
        disks.find { |row| row.source == Paths.disk(name) } || disks.first? || raise Error.new("#{name} has no disk to snapshot")
      end

      def drop_snapshot_metadata(name : String, snapshot : String) : Nil
        result = Virsh.run(["snapshot-delete", name, snapshot, "--metadata"], timeout: Virsh::QUICK)
        return if result.success? || result.stderr.includes?("no domain snapshot") || result.stderr.includes?("not found")
        raise Virsh.failure(result)
      end
    end
  end
end
