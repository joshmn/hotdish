require "../host"
require "../paths"
require "../shell"
require "../disk_owner"
require "../disk_places"
require "../backups/checkpoints"
require "../backups/domain_xml"
require "./virsh"
require "./parsers"
require "./import_xml"

module Hotdish
  class LocalHost < Host
    DISK_MOVE_TIMEOUT = 60.seconds

    private def in_place_problem(xml : String, target : String, source : String) : String?
      return "it's on a block device" if source.starts_with?("/dev/") || !source.starts_with?('/')
      return "its path goes through a link" unless File.realpath(source) == source
      format = Backups::DomainXml.driver_type(xml, target)
      return "it's a #{format || "raw"} image, and Hot Dish's backups and snapshots need qcow2" unless format == "qcow2"
      return "it's built on top of another image" if Backups::DomainXml.layered?(xml, target)
      probe = Shell.run("stat", ["-c", "%h|%F", "--", source], env: {"LC_ALL" => "C"}, timeout: Virsh::QUICK)
      return "Hot Dish couldn't look at the file" unless probe.success?
      "it isn't a plain file" unless probe.stdout.strip == "1|regular file"
    rescue error : Backups::Error | Shell::Error | File::Error
      "Hot Dish couldn't look at it: #{error.message}"
    end

    private def settle_disks(name : String) : Nil
      waiting = DiskPlaces.for(name).reject(&.stays)
      return if waiting.empty? || domain_up?(name)
      waiting.each { |place| settle_disk(name, place) }
    rescue error : Error | Shell::Error | File::Error | DiskPlaces::Error
      Log.warn { "leaving #{name}'s disks where they are: #{error.message}" }
    end

    private def settle_disk(name : String, place : DiskPlace) : Nil
      xml = Virsh.run!(["dumpxml", "--inactive", name], timeout: Virsh::QUICK).stdout
      current = Parsers::DiskXml.chain(xml, place.target).first?
      return unless current == place.source || current == place.path
      moved = File.exists?(place.path) && !File.exists?(place.source)
      unless moved
        return stay(name, place) unless same_filesystem?(place.source)
      end
      unless current == place.path
        Backups::Checkpoints.invalidate(name, "its disk is moving into hot dish's folder")
        Virsh.run!(["define", "/dev/stdin"], input: ImportXml.with_source(xml, place.target, place.path), timeout: Virsh::QUICK)
      end
      unless moved
        command, args = privileged(["take-vm-disk", name, place.source, File.basename(place.path)])
        taken = Shell.run(command, args, timeout: DISK_MOVE_TIMEOUT)
        unless File.exists?(place.path) && !File.exists?(place.source)
          Virsh.run!(["define", "/dev/stdin"], input: ImportXml.with_source(xml, place.target, place.source), timeout: Virsh::QUICK)
          Log.warn { "#{name}'s disk #{place.target} stays at #{place.source}: #{taken.stderr.strip.lines.last? || "the helper exited #{taken.exit_code}"}" }
          return stay(name, place)
        end
      end
      disk_inventory.invalidate(place.path)
      DiskPlaces.update(name, place.source) { nil }
      Log.info { "moved #{name}'s disk #{place.target} from #{place.source} to #{place.path}" }
    end

    private def same_filesystem?(source : String) : Bool
      probe = Shell.run("stat", ["-c", "%d", "--", Paths.disks, source], env: {"LC_ALL" => "C"}, timeout: Virsh::QUICK)
      rows = probe.stdout.lines
      probe.success? && rows.size == 2 && rows[0] == rows[1]
    end

    private def stay(name : String, place : DiskPlace) : Nil
      DiskPlaces.update(name, place.source, &.copy_with(stays: true))
    end

    private def need_home!(name : String) : Nil
      return if DiskPlaces.for(name).empty?
      raise Error.new("#{name}'s disk isn't in Hot Dish's folder yet. Shut #{name} down, then try again") if domain_up?(name)
      settle_disks(name)
      return if DiskPlaces.for(name).empty?
      raise Error.new("#{name}'s disk lives outside Hot Dish's folder, so it can't be restored in place. Restore it as a new VM instead")
    end

    private def settle_before_removal(name : String) : Nil
      return if DiskPlaces.for(name).empty?
      ignoring_not_running(Virsh.run(["destroy", name]))
      settle_disks(name)
    end

    private def need_writable!(name : String, path : String, what : String) : Nil
      return if !DiskPlaces.outside?(name, path) || File::Info.writable?(path)
      raise Error.new("Hot Dish can't change #{path} itself while #{name} is off, so start #{name} before #{what}")
    end
  end
end
