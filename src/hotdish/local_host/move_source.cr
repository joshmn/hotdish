module Hotdish
  class LocalHost < Host
    class MoveSource
      def initialize(@host : LocalHost)
      end

      def move_source(name : String) : HostTypes::MoveSource
        MoveStaging.new.check_move_name!(name)
        @host.disk_settler.settle_disks(name)
        xml = Virsh.run!(["dumpxml", "--inactive", name], timeout: Virsh::QUICK).stdout
        disk = begin
          Backups::DomainXml.primary_disk(xml, Paths.disk(name))
        rescue error : Backups::Error
          raise Error.new("#{name}: #{error.message}")
        end
        path = disk.source || raise Error.new("#{name}'s disk has no file behind it, so it can't be copied")
        raise Error.new("#{name}'s disk #{path} is missing") unless File.exists?(path)
        up = @host.inventory.domain_up?(name)
        @host.disk_settler.reclaim_disks(name) unless up
        foreign = move_foreign_snapshots(name)
        unless foreign.empty?
          raise Error.new("#{name} has snapshots Hot Dish didn't make (#{foreign.join(", ")}), so it can't move, delete them with virsh on #{@host.name} first")
        end
        entries = SnapshotStore.new.snapshot_entries(name)
        files = move_files(name, xml, disk, entries, up)
        snapshots = entries.map { |entry| HostTypes::MoveSnapshot.new(entry.name, Virsh.run!(["snapshot-dumpxml", name, entry.name], timeout: Virsh::QUICK).stdout) }
        main = files.select { |file| file.drive == disk.target }
        HostTypes::MoveSource.new(xml, path, main.last.format, File.size(path).to_i64, main.last.virtual_bytes, main.first.backing, files, snapshots)
      end

      private def move_foreign_snapshots(name : String) : Array(String)
        listed = Virsh.run(["snapshot-list", name, "--name"], timeout: Virsh::QUICK)
        return [] of String unless listed.success?
        Parsers::SnapshotXml.names(listed.stdout).reject { |snapshot| SNAPSHOT_NAME.matches?(snapshot) }
      end

      private def move_files(name : String, xml : String, primary : Backups::DomainXml::Disk, entries : Array(Parsers::SnapshotXml::Entry), up : Bool) : Array(HostTypes::MoveFile)
        drives = [{primary.target, primary.source.not_nil!}]
        Backups::DomainXml.data_disks(xml, primary).each { |disk| drives << {disk.target, disk.path} }
        files = [] of HostTypes::MoveFile
        drives.each do |target, top|
          overlays = entries.compact_map(&.disks[target]?)
          base = DiskPlaces.path(name, SnapshotStore.new.snapshot_base(entries, target) || top)
          if !overlays.empty? && DiskPlaces.outside?(name, base)
            raise Error.new("#{name}'s disk #{target} lives outside Hot Dish's folder, so delete its snapshots before moving it")
          end
          chain = [base] + overlays
          unless chain.last == top
            raise Error.new("#{name}'s disk #{target} runs from #{File.basename(top)}, but its snapshots end at #{File.basename(chain.last)}, so the files don't line up")
          end
          chain.each_with_index do |path, index|
            check_move_file!(name, path)
            raise Error.new("#{File.basename(path)} is missing, so #{name} can't move") unless File.exists?(path)
            format, virtual, backing = DiskPlaces.outside?(name, path) ? move_source_info(name, path) : move_layer_info(name, target, path, up, index > 0 ? chain[index - 1] : nil, index == chain.size - 1)
            below = backing && index > 0 && File.basename(backing) == File.basename(chain[index - 1]) ? File.basename(backing) : backing
            files << HostTypes::MoveFile.new(File.basename(DiskPlaces.home(name, path)), path, File.size(path).to_i64, virtual, format, target, below, index == chain.size - 1)
          end
        end
        files
      end

      private def move_source_info(name : String, path : String) : {String, Int64, String?}
        place = DiskPlaces.for(name).find { |found| found.source == path }
        return MoveStaging.new.move_image_info(path, shared: true) unless place
        {"qcow2", @host.disk_inventory.current_size(name, place.target), nil}
      end

      private def move_layer_info(name : String, target : String, path : String, up : Bool, below : String?, top : Bool) : {String, Int64, String?}
        MoveStaging.new.move_image_info(path, shared: true)
      rescue error : Error
        raise error unless up
        {"qcow2", top ? @host.disk_inventory.current_size(name, target) : 0_i64, below}
      end

      private def check_move_file!(name : String, path : String) : Nil
        return if DiskPlaces.outside?(name, path)
        unless File.dirname(path) == Paths.disks && DiskOwner::FILE_NAME.match(File.basename(path)).try(&.[1]) == name
          raise Error.new("#{path} isn't one of #{name}'s disk files in #{Paths.disks}, so it can't be copied")
        end
      end
    end
  end
end
