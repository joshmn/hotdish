module Hotdish
  class LocalHost < Host
    class ImportRun
      def initialize(@host : LocalHost)
      end

      def import_domain(spec : HostTypes::ImportSpec, reporter : Jobs::Reporter) : String
        name = spec.name
        info = @host.domain(name) || raise NotFound.new("no VM named #{name} on #{@host.name}")
        raise Error.new("#{name} changed since you looked at it, look again") unless info.uuid == spec.uuid
        raise Error.new("#{name} has to be running to bring it in") unless info.state.up?
        original = Virsh.run!(["dumpxml", "--inactive", name], timeout: Virsh::QUICK).stdout
        Dir.mkdir_p(Paths.disks)
        Dir.mkdir_p(Paths.console_logs)
        spec.disks.each do |disk|
          raise Error.new("#{disk.path} already exists, so #{name} can't be brought in") if File.exists?(disk.path)
        end
        copies = spec.disks.reject(&.source)
        moves = spec.disks.compact_map { |disk| disk.source.try { |source| DiskPlace.new(disk.target, source, disk.path, disk.bytes) } }
        check_in_place!(name, original, moves)
        copied = [] of HostTypes::ImportDiskSpec
        begin
          copies.each do |disk|
            reporter.check_cancelled!
            reporter.phase("copying #{disk.target} while #{name} keeps running")
            ImportCopy.new(@host).copy_disk(name, disk, spec.copy_mib, reporter)
            copied << disk
          end
        rescue error
          copies.each { |disk| File.delete?(disk.path) unless copied.includes?(disk) }
          raise error if copied.empty?
          put_back(name, original, copied, reporter)
          raise error
        end
        begin
          reporter.phase("saving hot dish's setup for #{name}, it takes over at the next restart")
          Virsh.run!(["define", "/dev/stdin"], input: ImportXml.convert(original, copies, Paths.console_log(name), spec.watchdog, spec.return_memory), timeout: Virsh::QUICK)
          @host.enable_vm_features(name)
          Virsh.run!(["autostart", name], timeout: Virsh::QUICK)
          DiskPlaces.save(name, moves)
        rescue error
          DiskPlaces.forget(name)
          put_back(name, original, copies, reporter)
          raise error
        end
        moves.each { |move| reporter.log("#{move.target} stays at #{move.source} and nothing was copied. if it's on the same filesystem it moves into hot dish's folder the next time hot dish starts #{name}") }
        copies.each { |disk| reporter.log("the old disk for #{disk.target} is still on #{@host.name}, delete it when you're sure #{name} is fine") }
        ImportXml.repoint(original, copies)
      end

      def import_revert(name : String, xml : String) : Nil
        current = Virsh.run!(["dumpxml", "--inactive", name], timeout: Virsh::QUICK).stdout
        Virsh.run!(["define", "/dev/stdin"], input: ImportXml.follow_disks(xml, current, Paths.disks), timeout: Virsh::QUICK)
        Virsh.ignoring_not_running(Virsh.run(["destroy", name]))
        Virsh.run!(["start", name])
      end

      private def check_in_place!(name : String, xml : String, moves : Array(DiskPlace)) : Nil
        return if moves.empty?
        live = Virsh.run!(["dumpxml", name], timeout: Virsh::QUICK).stdout
        moves.each do |move|
          raise Error.new("#{name}'s disk #{move.target} isn't #{move.source} anymore, look again") unless Parsers::DiskXml.chain(xml, move.target) == [move.source]
          problem = @host.disk_settler.in_place_problem(live, move.target, move.source)
          raise Error.new("#{name}'s disk #{move.target} can't stay in place, look again: #{problem}") if problem
        end
      end

      private def put_back(name : String, original : String, copied : Array(HostTypes::ImportDiskSpec), reporter : Jobs::Reporter) : Nil
        reporter.log("putting #{name} back the way it was, on the copied disks so nothing written since is lost")
        Virsh.run!(["define", "/dev/stdin"], input: ImportXml.repoint(original, copied), timeout: Virsh::QUICK)
        Virsh.run(["start", name]) unless @host.inventory.domain_up?(name)
      rescue error
        reporter.log("couldn't put #{name} back: #{error.message}")
      end
    end
  end
end
