require "../service"

module Hotdish
  module VMs
    module Service
      def self.resize(vm : VM, vcpus : Int32?, ram_mb : Int64?, disk_gb : Int64?, restart : Bool, actor : Audit::Actor) : Nil
        details = {
          "vcpus"   => vcpus.to_s,
          "ram_mb"  => ram_mb.to_s,
          "disk_gb" => disk_gb.to_s,
          "restart" => restart.to_s,
        }
        guarded(vm, actor, "vm.resize", details) do |current|
          apply_resize(current, vcpus, ram_mb, disk_gb, restart)
        end
      end

      private def self.apply_resize(current : VM, vcpus : Int32?, ram_mb : Int64?, disk_gb : Int64?, restart : Bool) : Nil
        if vcpus && (vcpus < 1 || vcpus > MAX_VCPUS)
          raise ValidationError.new("vCPUs must be between 1 and #{MAX_VCPUS}")
        end
        raise ValidationError.new("RAM must be at least #{MIN_RAM_MB} MB") if ram_mb && ram_mb < MIN_RAM_MB
        if disk_gb && disk_gb < current.disk_gb
          raise ValidationError.new("disks can only grow. #{current.name} has #{current.disk_gb} GB, so #{disk_gb} GB would shrink it")
        end

        new_vcpus = vcpus.try { |value| value == current.vcpus ? nil : value }
        new_ram = ram_mb.try { |value| value == current.ram_mb ? nil : value }
        new_disk = disk_gb.try { |value| value == current.disk_gb ? nil : value }
        raise ValidationError.new("#{current.name} already has those settings, so there's nothing to change") unless new_vcpus || new_ram || new_disk

        host = host_for(current)
        extra_vcpus = new_vcpus ? Math.max(new_vcpus - current.vcpus, 0) : 0
        extra_ram = new_ram ? Math.max(new_ram - current.ram_mb, 0_i64) : 0_i64
        extra_disk = new_disk ? new_disk - current.disk_gb : 0_i64
        if extra_vcpus > 0 || extra_ram > 0 || extra_disk > 0
          reasons = Capacity.check(host, extra_vcpus, extra_ram, extra_disk)
          raise CapacityError.new(reasons) unless reasons.empty?
        end

        if new_vcpus || new_ram
          host.set_resources(current.name, new_vcpus, new_ram)
          Hotdish.db.writer.exec(
            "UPDATE vms SET vcpus = ?, ram_mb = ?, updated_at = CAST(strftime('%s', 'now') AS INTEGER) WHERE id = ?",
            new_vcpus || current.vcpus, new_ram || current.ram_mb, current.id
          )
        end
        if new_disk
          host.grow_disk(current.name, new_disk)
          Hotdish.db.writer.exec("UPDATE vms SET disk_gb = ?, updated_at = CAST(strftime('%s', 'now') AS INTEGER) WHERE id = ?", new_disk, current.id)
        end
        restart_domain(host, current) if restart
        Repo.publish_state(current.id)
      end

      private def self.restart_domain(host : Host, vm : VM) : Nil
        info = host.domain(vm.name)
        return unless info && info.state.up?
        host.power(vm.name, HostTypes::PowerAction::Shutdown)
        unless wait_for_shut_off(host, vm.name, shutdown_timeout)
          if vm.protected?
            raise ProtectedError.new("#{vm.name} didn't shut down in #{shutdown_timeout.total_seconds.to_i} seconds and it is protected, so it wasn't forced off. the new size applies on its next restart")
          end
          host.power(vm.name, HostTypes::PowerAction::ForceOff)
          raise Error.new("#{vm.name} didn't turn off even after being forced off") unless wait_for_shut_off(host, vm.name, force_off_timeout)
        end
        host.power(vm.name, HostTypes::PowerAction::Start)
      end

      private def self.wait_for_shut_off(host : Host, name : String, timeout : Time::Span) : Bool
        deadline = Time.monotonic + timeout
        loop do
          info = host.domain(name)
          return true if info.nil? || info.state.shut_off?
          return false if Time.monotonic >= deadline
          sleep poll_interval
        end
      end
    end
  end
end
