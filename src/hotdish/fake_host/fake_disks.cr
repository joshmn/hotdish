require "../host"
require "../data_disk_names"
require "./fake_domain"

module Hotdish
  class FakeHost < Host
    record FakeDataDisk, target : String, size_gb : Int64, live : Bool

    @data_disks = {} of String => Hash(String, FakeDataDisk)
    property hot_add_works : Bool = true

    def add_data_disk(name : String, disk : HostTypes::DataDisk) : HostTypes::DiskAttach
      domain = fetch(name)
      raise Error.new(DataDiskNames::RULES) unless DataDiskNames.valid?(disk.name)
      raise Error.new(RescueState.refusal(name, "changing its disks")) if rescue?(name)
      forget_checkpoint(name)
      @mutex.synchronize do
        disks = @data_disks[name] ||= {} of String => FakeDataDisk
        raise Error.new("#{name} already has a disk called #{disk.name}") if disks.has_key?(disk.name)
        taken = disks.values.map(&.target).to_set
        target = ("b".."z").map { |letter| "vd#{letter}" }.find { |candidate| !taken.includes?(candidate) } || raise Error.new("#{name} has no free disk slots left (it can have at most #{LocalHost::DATA_DISK_TARGETS.size} extra disks)")
        live = domain.up? && hot_add_works
        disks[disk.name] = FakeDataDisk.new(target, disk.size_gb, live)
        if live && (running = domain.running_setup)
          domain.running_setup = running.copy_with(disks: (running.disks + [target]).sort)
        end
        HostTypes::DiskAttach.new(target, live)
      end
    end

    def grow_data_disk(name : String, disk : HostTypes::DataDisk) : Bool
      domain = fetch(name)
      raise Error.new("#{name} has snapshots, so delete them before growing a disk") unless domain.snapshots.empty?
      forget_checkpoint(name)
      @mutex.synchronize do
        current = @data_disks[name]?.try(&.[disk.name]?) || raise NotFound.new("#{name} has no disk called #{disk.name}")
        raise Error.new("disks can only grow: #{disk.name} is already #{current.size_gb} GB, so #{disk.size_gb} GB is too small") if disk.size_gb < current.size_gb
        @data_disks[name][disk.name] = current.copy_with(size_gb: disk.size_gb)
        domain.up? && current.live
      end
    end

    def remove_data_disk(name : String, disk : HostTypes::DataDisk) : Nil
      domain = fetch(name)
      raise Error.new("#{name} has snapshots, so delete them before removing a disk") unless domain.snapshots.empty?
      forget_checkpoint(name)
      @mutex.synchronize do
        removed = @data_disks[name]?.try(&.delete(disk.name))
        if removed && (running = domain.running_setup)
          domain.running_setup = running.copy_with(disks: running.disks - [removed.target])
        end
      end
    end

    def data_disks_ready? : Bool
      true
    end

    def data_disks(name : String) : Hash(String, FakeDataDisk)
      @mutex.synchronize { @data_disks[name]?.try(&.dup) || {} of String => FakeDataDisk }
    end

    private def fake_data_disk_bytes(name : String) : Int64
      @data_disks[name]?.try(&.values.sum(0_i64) { |disk| disk.size_gb * 1024_i64 * 1024 * 1024 }) || 0_i64
    end
  end
end
