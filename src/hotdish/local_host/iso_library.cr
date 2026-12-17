module Hotdish
  class LocalHost < Host
    class IsoLibrary
      def initialize(@host : LocalHost)
      end

      def iso_folder(folder : String) : HostTypes::IsoFolder
        checked = iso_rule { IsoRules.check_folder!(folder) }
        files = [] of HostTypes::IsoFile
        if real = existing_iso_folder(checked)
          Dir.each_child(real) do |child|
            next unless IsoRules::NAME_PATTERN.matches?(child)
            info = File.info?(File.join(real, child), follow_symlinks: false)
            next unless info && info.file?
            files << HostTypes::IsoFile.new(child, info.size.to_i64, info.modification_time.to_unix)
          end
        end
        total, free = @host.disk_inventory.disk_sizes(checked)
        HostTypes::IsoFolder.new(checked, files.sort_by(&.name), free, total)
      rescue error : File::Error
        raise Error.new("couldn't read the ISO folder #{folder}: #{error.message}")
      end

      private def existing_iso_folder(folder : String) : String?
        return nil unless File.exists?(folder) || File.symlink?(folder)
        iso_rule { IsoRules.real_folder!(folder) }
      end

      def prepare_iso_folder(folder : String) : String
        checked = iso_rule { IsoRules.check_folder!(folder) }
        iso_helper(["iso-folder", checked], "couldn't set up #{checked}")
        iso_rule { IsoRules.real_folder!(checked) }
      end

      def delete_iso(folder : String, name : String) : Nil
        checked = iso_rule { IsoRules.check_folder!(folder) }
        file = iso_rule { IsoRules.check_name!(name) }
        path = File.join(checked, file)
        if user = iso_user(path)
          raise Error.new("#{user} still has #{file} in its CD drive, eject it first")
        end
        iso_helper(["iso-remove", checked, file], "couldn't remove #{file}")
      end

      def iso_rule(& : -> T) : T forall T
        yield
      rescue error : IsoRules::Refused
        raise Error.new(error.message || "that ISO path was refused")
      end

      private def iso_helper(args : Array(String), failure : String) : String
        @host.helper_command.call(args, failure, ISO_HELPER_TIMEOUT, prefix_error: true).lines.last?.try(&.strip) || ""
      end

      def place_iso(folder : String, staged : String, name : String) : Int64
        output = iso_helper(["iso-place", folder, staged, name], "couldn't save #{name} in #{folder}")
        output.to_i64? || File.size(File.join(folder, name)).to_i64
      end

      def iso_staging : String
        dir = File.join(Paths.scratch, "isos")
        Dir.mkdir_p(dir, 0o750)
        dir
      end

      def iso_room(folder : String) : Int64
        _, folder_free = @host.disk_inventory.disk_sizes(folder)
        _, staging_free = @host.disk_inventory.disk_sizes(iso_staging)
        same = device_of(folder) == device_of(iso_staging)
        room = same ? folder_free : Math.min(folder_free, staging_free)
        Math.max(room - ISO_SPARE_BYTES, 0_i64)
      end

      private def iso_user(path : String) : String?
        names = Parsers::DomainList.parse(Virsh.run!(["list", "--all", "--name"], timeout: Virsh::QUICK).stdout)
        names.each do |domain_name|
          result = Virsh.run(["domblklist", domain_name, "--details"], timeout: Virsh::QUICK)
          next unless result.success?
          return domain_name if Parsers::Domblklist.parse(result.stdout).any? { |row| row.source == path }
        end
        nil
      end

      private def device_of(path : String) : UInt64?
        stat = uninitialized LibC::Stat
        return nil unless LibC.stat(path, pointerof(stat)) == 0
        stat.st_dev.to_u64
      end

      def iso_size_text(bytes : Int64) : String
        gib = bytes / GIB
        gib >= 1 ? "#{gib.round(1)} GB" : "#{(bytes / (1024 * 1024)).round} MB"
      end
    end
  end
end
