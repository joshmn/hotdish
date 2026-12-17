module Hotdish
  module VMs
    module Commands
      class Resize
        def initialize(@vm : VM, @vcpus : Int32?, @ram_mb : Int64?, @disk_gb : Int64?, @restart : Bool, @actor : Audit::Actor)
        end

        def call : Int64?
          restart = @restart
          disk_gb = @disk_gb
          ram_mb = @ram_mb
          vcpus = @vcpus
          vm = @vm
          details = {
            "vcpus"   => vcpus.to_s,
            "ram_mb"  => ram_mb.to_s,
            "disk_gb" => disk_gb.to_s,
            "restart" => restart.to_s,
          }
          Service.guarded(vm, @actor, "vm.resize", details) do |current|
            apply_resize(current, vcpus, ram_mb, disk_gb, restart, @actor)
          end
        end

        private def apply_resize(current : VM, vcpus : Int32?, ram_mb : Int64?, disk_gb : Int64?, restart : Bool, actor : Audit::Actor) : Int64?
          if vcpus && (vcpus < 1 || vcpus > Service::MAX_VCPUS)
            raise ValidationError.new("vCPUs must be between 1 and #{Service::MAX_VCPUS}")
          end
          raise ValidationError.new("RAM must be at least #{Service::MIN_RAM_MB} MB") if ram_mb && ram_mb < Service::MIN_RAM_MB
          if disk_gb && current.disk_gb == 0
            raise ValidationError.new("#{current.name} was adopted and its disk size is unknown, so its disk can't be resized from here")
          end
          if disk_gb && disk_gb < current.disk_gb
            raise ValidationError.new("disks can only grow. #{current.name} has #{current.disk_gb} GB, so #{disk_gb} GB would shrink it")
          end

          new_vcpus = vcpus.try { |value| value == current.vcpus ? nil : value }
          new_ram = ram_mb.try { |value| value == current.ram_mb ? nil : value }
          new_disk = disk_gb.try { |value| value == current.disk_gb ? nil : value }
          raise ValidationError.new("#{current.name} already has those settings, so there's nothing to change") unless new_vcpus || new_ram || new_disk

          host = Service.host_for(current)
          Capacity.lock.synchronize { change_resources(current, host, new_vcpus, new_ram, new_disk) }
          Repo.publish_state(current.id)
          Pending.refresh(Repo.find!(current.id))
          restart ? RestartJob.new.enqueue_restart(host, current, actor, "resize") : nil
        end

        private def change_resources(current : VM, host : Host, new_vcpus : Int32?, new_ram : Int64?, new_disk : Int64?) : Nil
          extra_vcpus = new_vcpus ? Math.max(new_vcpus - current.vcpus, 0) : 0
          extra_ram = new_ram ? Math.max(new_ram - current.ram_mb, 0_i64) : 0_i64
          extra_disk = new_disk ? new_disk - current.disk_gb : 0_i64
          if extra_vcpus > 0 || extra_ram > 0 || extra_disk > 0
            reasons = Capacity.check(host, extra_vcpus, extra_ram, extra_disk)
            raise CapacityError.new(reasons) unless reasons.empty?
          end

          reject_snapshots!(host, current) if new_disk

          if new_vcpus || new_ram
            host.set_resources(current.name, new_vcpus, new_ram)
            Hotdish.db.writer.exec(
              "UPDATE vms SET vcpus = ?, ram_mb = ?, updated_at = unixepoch() WHERE id = ?",
              new_vcpus || current.vcpus, new_ram || current.ram_mb, current.id
            )
          end
          if new_disk
            Backups::ChainReset.mark(current.id, "disk grown")
            host.grow_disk(current.name, new_disk)
            Hotdish.db.writer.exec("UPDATE vms SET disk_gb = ?, updated_at = unixepoch() WHERE id = ?", new_disk, current.id)
          end
        end

        private def reject_snapshots!(host : Host, vm : VM) : Nil
          snapshots = begin
            host.list_snapshots(vm.name)
          rescue Host::Error
            [] of HostTypes::SnapshotInfo
          end
          raise Error.new("delete #{vm.name}'s snapshots first, then grow the disk") unless snapshots.empty?
        end
      end
    end
  end
end
