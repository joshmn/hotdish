require "../host"
require "../paths"
require "../shell"
require "../data_disk_names"
require "../disk_places"
require "./virsh"
require "./parsers"
require "./cloud_init"

module Hotdish
  class LocalHost < Host
    class DiskInventory
      DATA_DISK_TARGETS = ("b".."z").map { |letter| "vd#{letter}" }
      @disk_sizes = {} of String => {Time, Int64}
      @disk_mutex = Mutex.new

      def invalidate(path : String) : Nil
        @disk_mutex.synchronize { @disk_sizes.delete(path) }
      end

      def vm_disk_usage : Array(HostTypes::VmDiskUsage)
        names = Parsers::DomainList.parse(Virsh.run!(["list", "--all", "--name"], timeout: Virsh::QUICK).stdout)
        files = names.to_h { |name| {name, vm_files(name)} }
        paths = files.values.flatten
        return [] of HostTypes::VmDiskUsage if paths.empty?
        sizes = Parsers::Du.parse(Shell.run("du", ["-B1", "--"] + paths, env: {"LC_ALL" => "C"}, timeout: 30.seconds).stdout)
        files.compact_map do |name, owned|
          known = owned.compact_map { |path| sizes[path]? }
          next if known.empty?
          HostTypes::VmDiskUsage.new(name, known.sum)
        end
      end

      def virtual_size(path : String, force : Bool = false) : Int64
        args = ["info", "--output=json"]
        args << "--force-share" if force
        args << path
        Parsers::QemuImg.virtual_size(Shell.run!("qemu-img", args, timeout: Virsh::QUICK).stdout)
      end

      def current_size(name : String, target : String) : Int64
        text = Virsh.run!(["domblkinfo", name, target], timeout: Virsh::QUICK).stdout
        line = text.lines.find(&.starts_with?("Capacity:"))
        line.try(&.partition(':')[2].strip.to_i64?) || raise Error.new("couldn't read the size of #{name}'s disk #{target}")
      end

      def vm_files(name : String) : Array(String)
        (Dir.glob(File.join(Paths.disks, "#{name}.qcow2*")) + Dir.glob(File.join(Paths.disks, "#{name}_*.qcow2*")) + DiskPlaces.for(name).map(&.source)).uniq.sort!
      end

      def allocated_virtual_bytes(name : String) : Int64
        paths = [Paths.disk(name)] + Dir.glob(File.join(Paths.disks, "#{name}_*.qcow2"))
        paths.sum(0_i64) { |path| path_virtual_bytes(path) } + DiskPlaces.for(name).sum(0_i64, &.bytes)
      end

      def path_virtual_bytes(path : String) : Int64
        modified = File.info?(path).try(&.modification_time)
        return 0_i64 unless modified
        cached = @disk_mutex.synchronize { @disk_sizes[path]? }
        return cached[1] if cached && cached[0] == modified
        size = virtual_size(path, force: true)
        @disk_mutex.synchronize { @disk_sizes[path] = {modified, size} }
        size
      rescue Error | Shell::Error
        0_i64
      end

      def disk_sizes(path : String) : {Int64, Int64}
        probe = path
        while !File.exists?(probe) && probe != "/"
          probe = File.dirname(probe)
        end
        Parsers::Df.sizes(Shell.run("df", ["-B1", "--output=size,avail", probe], env: {"LC_ALL" => "C"}, timeout: Virsh::QUICK).stdout) || {0_i64, 0_i64}
      end

      def disk_sources(name : String) : Array(String)
        result = Virsh.run(["domblklist", name, "--details"], timeout: Virsh::QUICK)
        return [] of String unless result.success?
        Parsers::Domblklist.parse(result.stdout).select { |row| row.device == "disk" }.compact_map(&.source)
      end

      def data_disk_files(name : String) : Array(String)
        return [] of String unless CloudInit::NAME_PATTERN.matches?(name) && Dir.exists?(Paths.disks)
        Dir.children(Paths.disks).compact_map do |file|
          path = File.join(Paths.disks, file)
          path if data_disk_file?(name, path)
        end.sort!
      end

      def data_disk_file?(name : String, path : String) : Bool
        return false unless File.dirname(File.expand_path(path)) == File.expand_path(Paths.disks)
        base = File.basename(path)
        prefix = "#{name}_"
        return false unless base.starts_with?(prefix) && base.ends_with?(".qcow2")
        DataDiskNames.valid?(base[prefix.size...-6])
      end

      def inside_disks?(path : String) : Bool
        root = File.expand_path(Paths.disks)
        File.expand_path(path).starts_with?("#{root}/")
      end

      def check_kept_data_disks!(spec : HostTypes::ProvisionSpec) : Nil
        targets = Set(String).new
        spec.data_disks.each do |disk|
          raise Error.new(DataDiskNames::RULES) unless DataDiskNames.valid?(disk.name)
          target = disk.target || raise Error.new("the extra disk #{disk.name} has no device name to attach it at")
          raise Error.new("#{target} isn't a device name Hot Dish can attach an extra disk at") unless DATA_DISK_TARGETS.includes?(target)
          raise Error.new("two extra disks both want #{target}") unless targets.add?(target)
          path = DiskPlaces.path(spec.name, Paths.data_disk(spec.name, disk.name))
          raise Error.new("the extra disk #{disk.name} isn't on the host at #{path}") unless File.exists?(path)
        end
      end
    end
  end
end
