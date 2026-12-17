module Hotdish
  class LocalHost < Host
    class DomainRemoval
      def initialize(@disks : DiskInventory, @networking : Networking)
      end

      def call(name : String, keep_data_disks : Bool) : Nil
        ignoring_missing(Virsh.run(["destroy", name]))
        sources = @disks.disk_sources(name)
        places = DiskPlaces.for(name)
        check_unverified_disks(name, places, keep_data_disks) if sources.empty?
        outside = places.select { |place| sources.any? { |source| source == place.source || source.starts_with?("#{place.path}.hd-") } }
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
        failures = [] of String
        dropped.each do |place|
          begin
            DiskOwner.delete_outside(name, place.source)
          rescue error : DiskOwner::Error | Shell::Error
            kept << place.copy_with(stays: true)
            failures << "#{place.source} (#{error.message})"
          end
        end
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
        unless failures.empty?
          message = "#{name} is gone but Hot Dish couldn't delete these disks: #{failures.join(", ")}. Check them on the host before retrying cleanup"
          Log.warn { message }
          raise Host::Error.new(message)
        end
      end

      private def check_unverified_disks(name : String, places : Array(DiskPlace), keep_data_disks : Bool) : Nil
        places.each do |place|
          next if keep_data_disks && place.path != Paths.disk(name)
          begin
            File.info(place.source, follow_symlinks: false)
          rescue File::NotFoundError
            next
          end
          raise Host::Error.new("Hot Dish can't verify that #{place.source} still belongs to #{name}. Check the disk on the host before retrying cleanup")
        end
      end

      private def ignoring_missing(result : Shell::Result) : Nil
        return if result.success? || result.stderr.includes?("not running") || Virsh.not_found?(result.stderr)
        raise Virsh.failure(result)
      end
    end
  end
end
