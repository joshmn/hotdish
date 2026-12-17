module Hotdish
  class LocalHost < Host
    class DataDiskChecks
      def check_data_disk!(name : String, disk : HostTypes::DataDisk) : Nil
        raise Error.new("#{name} isn't a valid VM name") unless Virsh::NAME_PATTERN.matches?(name)
        raise Error.new(DataDiskNames::RULES) unless DataDiskNames.valid?(disk.name)
        raise Error.new(RescueState.refusal(name, "changing its disks")) if RescueState.active?(name)
      end

      def refuse_data_disk_snapshots!(name : String, what : String) : Nil
        listed = Virsh.run!(["snapshot-list", name, "--name"], timeout: Virsh::QUICK).stdout
        return if Parsers::SnapshotXml.names(listed).empty?
        raise Error.new("#{name} has snapshots, so delete them before #{what}")
      end

      def config_disk_rows(name : String) : Array(Parsers::Domblklist::Row)
        Parsers::Domblklist.parse(Virsh.run!(["domblklist", name, "--inactive", "--details"], timeout: Virsh::QUICK).stdout)
      end

      def live_disk_rows(name : String) : Array(Parsers::Domblklist::Row)
        result = Virsh.run(["domblklist", name, "--details"], timeout: Virsh::QUICK)
        return [] of Parsers::Domblklist::Row unless result.success?
        Parsers::Domblklist.parse(result.stdout)
      end
    end
  end
end
