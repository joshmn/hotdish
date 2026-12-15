require "../host"
require "file_utils"
require "./inventory"
require "./networking"
require "./disk_inventory"
require "./guest_commands"
require "./guest_timing"
require "../backups/checkpoints"
require "../rescue_state"
require "../disk_owner"
require "../disk_places"
require "../runtime"

module Hotdish
  class LocalHost < Host
    class DiskStorage
      GIB = 1024_i64 * 1024 * 1024
      @pending_growth = Set(String).new
      @growth_mutex = Mutex.new

      def initialize(@inventory : Inventory, @disks : DiskInventory, @networking : Networking, @agent : GuestAgent, @guest : GuestCommands, @timing : GuestTiming, @reclaim_snapshots : Proc(String, Nil))
      end

      def grow_disk(name : String, disk_gb : Int64) : Nil
        path = DiskPlaces.path(name, Paths.disk(name))
        place = DiskPlaces.for(name).find { |found| found.source == path }
        raise Error.new("#{name} has no disk at #{path}") unless File.exists?(path)
        up = @inventory.domain_up?(name)
        @reclaim_snapshots.call(name) unless up
        wanted = disk_gb * GIB
        current = place ? @disks.current_size(name, place.target) : @disks.virtual_size(path, force: true)
        raise Error.new("disks can only grow, #{name} is #{current // GIB} GB and you asked for #{disk_gb} GB") if wanted < current
        return if wanted == current
        Backups::Checkpoints.invalidate(name, "the disk was resized")
        if up
          rows = Parsers::Domblklist.parse(Virsh.run!(["domblklist", name, "--details"], timeout: Virsh::QUICK).stdout)
          target = Parsers::Domblklist.disk_target(rows, path) || raise Error.new("couldn't find the disk device of #{name}")
          Virsh.run!(["blockresize", name, target, (wanted // 1024).to_s])
          @disks.invalidate(path)
          if @agent.ping(name)
            grow_guest_filesystem(name)
          else
            mark_growth_pending(name)
          end
        else
          DiskOwner.reclaim(name) if place
          if place && !File::Info.writable?(path)
            raise Error.new("Hot Dish can't change #{path} itself while #{name} is off, so start #{name} before growing its disk")
          end
          Shell.run!("qemu-img", ["resize", path, wanted.to_s], timeout: 5.minutes)
          @disks.invalidate(path)
          mark_growth_pending(name)
        end
        DiskPlaces.update(name, path, &.copy_with(bytes: wanted)) if place
      end

      def run_pending_growth(name : String, wait : Time::Span = 5.minutes) : Nil
        return unless growth_pending?(name)
        started = Time.instant
        until @agent.ping(name)
          return if Time.instant - started >= wait || Runtime.stopping?
          sleep @timing.poll_interval
        end
        grow_guest_filesystem(name)
      end

      def growth_pending?(name : String) : Bool
        @growth_mutex.synchronize { @pending_growth.includes?(name) }
      end

      def remove_domain(name : String) : Nil
        remove_domain_and_disks(name, keep_data_disks: false)
      end

      def remove_domain_keeping_data_disks(name : String) : Nil
        remove_domain_and_disks(name, keep_data_disks: true)
      end

      private def remove_domain_and_disks(name : String, keep_data_disks : Bool) : Nil
        ignoring_missing(Virsh.run(["destroy", name]))
        sources = @disks.disk_sources(name)
        outside = DiskPlaces.for(name).select { |place| sources.any? { |source| source == place.source || source.starts_with?("#{place.path}.hd-") } }
        result = Virsh.run(["undefine", name, "--nvram", "--managed-save", "--snapshots-metadata", "--checkpoints-metadata"])
        unless result.success?
          if Virsh.not_found?(result.stderr)
          elsif result.stderr.includes?("nvram") || result.stderr.includes?("unsupported") || result.stderr.includes?("invalid argument")
            fallback = Virsh.run(["undefine", name, "--managed-save", "--snapshots-metadata", "--checkpoints-metadata"])
            raise Virsh.failure(fallback) unless fallback.success? || Virsh.not_found?(fallback.stderr)
          else
            raise Virsh.failure(result)
          end
        end
        @networking.remove_firewall_filter(name)
        Backups::Checkpoints.forget(name)
        data = @disks.data_disk_files(name)
        owned = ([Paths.disk(name)] + sources + data).uniq
        owned.reject! { |source| data.includes?(source) || @disks.data_disk_file?(name, source) } if keep_data_disks
        kept, dropped = outside.partition { |place| keep_data_disks && place.path != Paths.disk(name) }
        dropped.each { |place| delete_outside(name, place.source) }
        DiskPlaces.save(name, kept)
        owned.each do |source|
          next if outside.any? { |place| place.source == source }
          if @disks.inside_disks?(source)
            File.delete?(source)
            @disks.invalidate(source)
          else
            Log.warn { "not deleting #{source} for #{name}, it's outside #{Paths.disks}" }
          end
        end
        begin
          File.delete?(Paths.console_log(name))
        rescue error : File::Error
          Log.info { "couldn't delete the console log for #{name}, libvirt owns it: #{error.message}" }
        end
        FileUtils.rm_rf(File.join(Paths.seeds, name))
        FileUtils.rm_rf(RescueState.dir(name))
        @growth_mutex.synchronize { @pending_growth.delete(name) }
      end

      private def delete_outside(name : String, source : String) : Nil
        DiskOwner.delete_outside(name, source)
      rescue error : DiskOwner::Error
        Log.warn { "#{name} is gone but its disk is still there: #{error.message}" }
      end

      private def grow_guest_filesystem(name : String) : Nil
        @growth_mutex.synchronize { @pending_growth.delete(name) }
        {"growpart", "resizefs"}.each do |module_name|
          result = @guest.run(name, ["cloud-init", "single", "--name", module_name], 2.minutes, nil)
          if result.success?
            Log.info { "cloud-init #{module_name} finished on #{name}" }
          else
            Log.warn { "cloud-init #{module_name} on #{name} exited #{result.exit_code}: #{result.stderr.strip}" }
          end
        end
      rescue error : Error
        mark_growth_pending(name)
        Log.warn { "couldn't grow the filesystem inside #{name}, will try again next time it starts: #{error.message}" }
      end

      private def mark_growth_pending(name : String) : Nil
        @growth_mutex.synchronize { @pending_growth << name }
      end

      private def ignoring_missing(result : Shell::Result) : Nil
        return if result.success? || result.stderr.includes?("not running") || Virsh.not_found?(result.stderr)
        raise Virsh.failure(result)
      end
    end
  end
end
