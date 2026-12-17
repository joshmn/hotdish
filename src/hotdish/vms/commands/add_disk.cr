module Hotdish
  module VMs
    module Commands
      class AddDisk
        def initialize(@vm : VM, @name : String?, @size_gb : Int64?, @actor : Audit::Actor)
        end

        def call : Disks::Outcome
          size_gb = @size_gb
          name = @name
          vm = @vm
          clean = (name || "").strip.downcase
          details = {"disk" => clean, "size_gb" => size_gb.to_s}
          Service.guarded(vm, @actor, "vm.disk_add", details) do |current|
            DiskGuard.new.refuse_moving!(current)
            raise ValidationError.new(DataDiskNames::RULES) unless DataDiskNames.valid?(clean)
            size = DiskGuard.new.check_size!(size_gb)
            raise ValidationError.new("#{current.name} already has a disk called #{clean}") if DiskRepository.new.find?(current.id, clean)
            raise ValidationError.new("#{current.name} already has #{Disks::MAX_DISKS} extra disks, which is the most Hot Dish will add") if DiskRepository.new.list(current.id).size >= Disks::MAX_DISKS
            host = Service.host_for(current)
            attach = Capacity.lock.synchronize do
              reasons = Capacity.check(host, 0, 0_i64, size)
              raise CapacityError.new(reasons) unless reasons.empty?
              DiskGuard.new.refuse_snapshots!(host, current, "add a disk")
              added = host.add_data_disk(current.name, HostTypes::DataDisk.new(clean, size))
              Hotdish.db.writer.exec(
                "INSERT INTO vm_disks (vm_id, name, target, size_gb, pending_start) VALUES (?, ?, ?, ?, ?)",
                current.id, clean, added.target, size, added.live ? 0 : 1
              )
              added
            end
            Backups::ChainReset.mark(current.id, "extra disk added")
            Pending.refresh(current)
            disk = DiskRepository.new.find?(current.id, clean).not_nil!
            Repo.publish_state(current.id)
            message = if attach.live
                        "Added #{clean} (#{size} GB). Inside #{current.name} it's #{disk.by_id}, and it usually shows up as #{disk.device} too."
                      else
                        "Added #{clean} (#{size} GB). #{current.name} is off or couldn't take a new disk while running, so the disk shows up the next time Hot Dish starts #{current.name}, as #{disk.by_id}."
                      end
            Disks::Outcome.new(disk, message)
          end
        end
      end
    end
  end
end
