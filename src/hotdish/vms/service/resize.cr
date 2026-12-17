require "../service"
require "../../backups/chain_reset"
require "../pending"
require "./import"

module Hotdish
  module VMs
    module Service
      def self.resize(vm : VM, vcpus : Int32?, ram_mb : Int64?, disk_gb : Int64?, restart : Bool, actor : Audit::Actor) : Int64?
        details = {
          "vcpus"   => vcpus.to_s,
          "ram_mb"  => ram_mb.to_s,
          "disk_gb" => disk_gb.to_s,
          "restart" => restart.to_s,
        }
        guarded(vm, actor, "vm.resize", details) do |current|
          apply_resize(current, vcpus, ram_mb, disk_gb, restart, actor)
        end
      end

      private def self.apply_resize(current : VM, vcpus : Int32?, ram_mb : Int64?, disk_gb : Int64?, restart : Bool, actor : Audit::Actor) : Int64?
        if vcpus && (vcpus < 1 || vcpus > MAX_VCPUS)
          raise ValidationError.new("vCPUs must be between 1 and #{MAX_VCPUS}")
        end
        raise ValidationError.new("RAM must be at least #{MIN_RAM_MB} MB") if ram_mb && ram_mb < MIN_RAM_MB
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

        host = host_for(current)
        Capacity.lock.synchronize { change_resources(current, host, new_vcpus, new_ram, new_disk) }
        Repo.publish_state(current.id)
        Pending.refresh(Repo.find!(current.id))
        restart ? enqueue_restart(host, current, actor, "resize") : nil
      end

      private def self.change_resources(current : VM, host : Host, new_vcpus : Int32?, new_ram : Int64?, new_disk : Int64?) : Nil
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

      private def self.reject_snapshots!(host : Host, vm : VM) : Nil
        snapshots = begin
          host.list_snapshots(vm.name)
        rescue Host::Error
          [] of HostTypes::SnapshotInfo
        end
        raise Error.new("delete #{vm.name}'s snapshots first, then grow the disk") unless snapshots.empty?
      end

      def self.enqueue_restart(host : Host, vm : VM, actor : Audit::Actor, reason : String, extra : Hash(String, String) = {} of String => String) : Int64
        details = {"reason" => reason}.merge(extra)
        enqueue_claimed("vm.restart", host, vm.id, vm.name, actor, details) do |reporter|
          begin
            current = Repo.find!(vm.id)
            if fallback = import_fallback(vm.id)
              finish_import(host, current, fallback, reporter)
            else
              restart_domain(host, current, reporter)
            end
            Hotdish.db.writer.exec("DELETE FROM vm_restarts WHERE vm_id = ?", vm.id)
            if state = Pending.refresh(current)
              reporter.log(state.waiting? ? "#{vm.name} still has #{state.changes.size} #{state.changes.size == 1 ? "change" : "changes"} waiting: #{state.changes.map(&.label).join(", ")}" : "#{vm.name} runs with all its saved settings")
            end
            Audit.record("vm.restart", actor, vm.name, details)
          rescue error
            Audit.record("vm.restart", actor, vm.name, details.merge({"error" => error.message.to_s}), Audit::Result::Failed)
            raise error
          end
        end
      end

      def self.settle_restart(vm : VM, job : Jobs::Job, reporter : Jobs::Reporter) : Nil
        last = Jobs.phases(job.id).last?.try(&.phase) || return
        stopping = last == "shutting down #{vm.name}" || last == "waiting for #{vm.name} to finish shutting down"
        return unless stopping || last == "starting #{vm.name}"
        host = Hosts.get(job.host_id)
        info = host.domain(vm.name) || return
        if info.state.up?
          return unless stopping
          enqueue_restart(host, vm, job.audit_actor, "a restart the panel restart cut off")
          reporter.log("#{vm.name} was shutting down for a restart, so Hot Dish queued the restart again")
          return
        end
        host.power(vm.name, HostTypes::PowerAction::Start)
        Hotdish.db.writer.exec("UPDATE vm_disks SET pending_start = 0, updated_at = unixepoch() WHERE vm_id = ?", vm.id)
        reporter.log("#{vm.name} was off partway through its restart, so Hot Dish started it")
      rescue error : Host::Error
        reporter.log("couldn't finish #{vm.name}'s restart: #{error.message}. Start it from its page")
      end

      private def self.restart_domain(host : Host, vm : VM, reporter : Jobs::Reporter) : Nil
        info = host.domain(vm.name)
        unless info && info.state.up?
          reporter.log("#{vm.name} isn't running, so it wasn't restarted. Its saved settings apply when it next starts")
          return
        end
        reporter.phase("shutting down #{vm.name}")
        host.power(vm.name, HostTypes::PowerAction::Shutdown)
        unless wait_for_shut_off(host, vm.name, shutdown_timeout)
          if vm.protected?
            wait_for_slow_shutdown(host, vm, reporter)
          else
            reporter.log("#{vm.name} didn't shut down in time, forcing it off")
            host.power(vm.name, HostTypes::PowerAction::ForceOff)
            raise Error.new("#{vm.name} didn't turn off even after being forced off") unless wait_for_shut_off(host, vm.name, force_off_timeout)
          end
        end
        reporter.phase("starting #{vm.name}")
        host.power(vm.name, HostTypes::PowerAction::Start)
        Hotdish.db.writer.exec("UPDATE vm_disks SET pending_start = 0, updated_at = unixepoch() WHERE vm_id = ?", vm.id)
      end

      private def self.wait_for_slow_shutdown(host : Host, vm : VM, reporter : Jobs::Reporter) : Nil
        reporter.phase("waiting for #{vm.name} to finish shutting down")
        reporter.log("#{vm.name} is taking a while to shut down. it's protected, so hot dish won't force it off. it starts again as soon as it's off")
        return if wait_for_shut_off(host, vm.name, slow_shutdown_timeout)
        waited = (shutdown_timeout + slow_shutdown_timeout).total_minutes.round.to_i
        raise ProtectedError.new("#{vm.name} didn't shut down within #{waited} minutes and it's protected, so it wasn't forced off. If it turns off later, start it from its page. Its saved settings apply then")
      end

      private def self.wait_for_shut_off(host : Host, name : String, timeout : Time::Span) : Bool
        deadline = Time.instant + timeout
        loop do
          info = host.domain(name)
          return true if info.nil? || info.state.shut_off?
          return false if Time.instant >= deadline
          sleep poll_interval
        end
      end
    end
  end
end
