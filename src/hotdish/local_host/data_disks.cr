require "xml"
require "../host"
require "../paths"
require "../shell"
require "../data_disk_names"
require "../rescue_state"
require "./virsh"
require "./parsers"

module Hotdish
  class LocalHost < Host
    DATA_DISK_TARGETS = ("b".."z").map { |letter| "vd#{letter}" }
    DATA_DISK_MAX_GB  = 65536_i64

    property data_disk_detach_wait : Time::Span = 15.seconds

    def add_data_disk(name : String, disk : HostTypes::DataDisk) : HostTypes::DiskAttach
      check_data_disk!(name, disk)
      raise Error.new("#{disk.size_gb} GB isn't a disk size Hot Dish can make") unless disk.size_gb > 0 && disk.size_gb <= DATA_DISK_MAX_GB
      path = Paths.data_disk(name, disk.name)
      raise Error.new("#{path} already exists, so #{name} may already have a disk called #{disk.name}") if File.exists?(path)
      taken = (config_disk_rows(name) + live_disk_rows(name)).map(&.target).to_set
      target = DATA_DISK_TARGETS.find { |candidate| !taken.includes?(candidate) } || raise Error.new("#{name} has no free disk slots left (it can have at most #{DATA_DISK_TARGETS.size} extra disks)")
      Backups::Checkpoints.invalidate(name, "an extra disk is being added")
      Dir.mkdir_p(Paths.disks)
      Shell.run!("qemu-img", ["create", "-f", "qcow2", path, "#{disk.size_gb}G"], timeout: IMAGE_TIMEOUT)
      device = LocalHost.data_disk_xml(path, target, disk.name)
      live = false
      begin
        if domain_up?(name)
          both = Virsh.run(["attach-device", name, "/dev/stdin", "--live", "--config"], input: device, timeout: Virsh::DEFAULT_TIMEOUT)
          if both.success?
            live = true
          else
            Log.warn { "couldn't hot add #{disk.name} to #{name}, it attaches on the next start: #{both.stderr.strip}" }
            Virsh.run!(["attach-device", name, "/dev/stdin", "--config"], input: device, timeout: Virsh::DEFAULT_TIMEOUT)
          end
        else
          Virsh.run!(["attach-device", name, "/dev/stdin", "--config"], input: device, timeout: Virsh::DEFAULT_TIMEOUT)
        end
      rescue error
        File.delete?(path)
        raise error
      end
      @disk_mutex.synchronize { @disk_sizes.delete(path) }
      HostTypes::DiskAttach.new(target, live)
    end

    def grow_data_disk(name : String, disk : HostTypes::DataDisk) : Bool
      check_data_disk!(name, disk)
      refuse_data_disk_snapshots!(name, "growing a disk")
      path = Paths.data_disk(name, disk.name)
      raise NotFound.new("#{name} has no disk called #{disk.name}") unless File.exists?(path)
      wanted = disk.size_gb * GIB
      current = virtual_size(path, force: true)
      raise Error.new("disks can only grow: #{disk.name} is already #{current // GIB} GB, so #{disk.size_gb} GB is too small") if wanted < current
      Backups::Checkpoints.invalidate(name, "an extra disk is being grown") unless wanted == current
      live_target = domain_up?(name) ? live_disk_rows(name).find { |row| row.source == path }.try(&.target) : nil
      grown = if live_target
                Virsh.run!(["blockresize", name, live_target, "#{wanted // 1024}KiB"]) unless wanted == current
                true
              else
                Shell.run!("qemu-img", ["resize", path, wanted.to_s], timeout: 5.minutes) unless wanted == current
                false
              end
      @disk_mutex.synchronize { @disk_sizes.delete(path) }
      grown
    end

    def remove_data_disk(name : String, disk : HostTypes::DataDisk) : Nil
      check_data_disk!(name, disk)
      refuse_data_disk_snapshots!(name, "removing a disk")
      Backups::Checkpoints.invalidate(name, "an extra disk is being removed")
      path = Paths.data_disk(name, disk.name)
      if domain_up?(name) && (live = live_disk_rows(name).find { |row| row.source == path })
        Virsh.run!(["detach-disk", name, live.target, "--live"], timeout: Virsh::DEFAULT_TIMEOUT)
        deadline = Time.instant + data_disk_detach_wait
        while live_disk_rows(name).any? { |row| row.source == path }
          if Time.instant >= deadline
            raise Error.new("#{name} didn't let go of #{disk.name}, so nothing was removed. unmount it inside #{name} and try again, or shut #{name} down first")
          end
          sleep poll_interval
        end
      end
      if configured = config_disk_rows(name).find { |row| row.source == path }
        Virsh.run!(["detach-disk", name, configured.target, "--config"], timeout: Virsh::DEFAULT_TIMEOUT)
      end
      File.delete?(path)
      @disk_mutex.synchronize { @disk_sizes.delete(path) }
    end

    def data_disks_ready? : Bool
      true
    end

    def self.data_disk_xml(path : String, target : String, serial : String) : String
      XML.build_fragment(indent: "  ") do |xml|
        xml.element("disk", {"type" => "file", "device" => "disk"}) do
          xml.element("driver", {"name" => "qemu", "type" => "qcow2", "discard" => "unmap"})
          xml.element("source", {"file" => path})
          xml.element("target", {"dev" => target, "bus" => "virtio"})
          xml.element("serial") { xml.text(serial) }
        end
      end
    end

    private def check_data_disk!(name : String, disk : HostTypes::DataDisk) : Nil
      raise Error.new("#{name} isn't a valid VM name") unless Virsh::NAME_PATTERN.matches?(name)
      raise Error.new(DataDiskNames::RULES) unless DataDiskNames.valid?(disk.name)
      raise Error.new(RescueState.refusal(name, "changing its disks")) if RescueState.active?(name)
    end

    private def refuse_data_disk_snapshots!(name : String, what : String) : Nil
      listed = Virsh.run!(["snapshot-list", name, "--name"], timeout: Virsh::QUICK).stdout
      return if Parsers::SnapshotXml.names(listed).empty?
      raise Error.new("#{name} has snapshots, so delete them before #{what}")
    end

    private def config_disk_rows(name : String) : Array(Parsers::Domblklist::Row)
      Parsers::Domblklist.parse(Virsh.run!(["domblklist", name, "--inactive", "--details"], timeout: Virsh::QUICK).stdout)
    end

    private def live_disk_rows(name : String) : Array(Parsers::Domblklist::Row)
      result = Virsh.run(["domblklist", name, "--details"], timeout: Virsh::QUICK)
      return [] of Parsers::Domblklist::Row unless result.success?
      Parsers::Domblklist.parse(result.stdout)
    end
  end
end
