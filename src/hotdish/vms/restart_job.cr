module Hotdish
  module VMs
    class RestartJob
      def enqueue_restart(host : Host, vm : VM, actor : Audit::Actor, reason : String, extra : Hash(String, String) = {} of String => String) : Int64
        details = {"reason" => reason}.merge(extra)
        Service.enqueue_claimed("vm.restart", host, vm.id, vm.name, actor, details) do |reporter|
          Audit.track("vm.restart", actor, vm.name, details) do
            current = Repo.find!(vm.id)
            if fallback = FinishImport.new.import_fallback(vm.id)
              FinishImport.new.finish_import(host, current, fallback, reporter)
            else
              restart_domain(host, current, reporter)
            end
            Hotdish.db.writer.exec("DELETE FROM vm_restarts WHERE vm_id = ?", vm.id)
            if state = Pending.refresh(current)
              reporter.log(state.waiting? ? "#{vm.name} still has #{state.changes.size} #{state.changes.size == 1 ? "change" : "changes"} waiting: #{state.changes.map(&.label).join(", ")}" : "#{vm.name} runs with all its saved settings")
            end
          end
        end
      end

      def settle_restart(vm : VM, job : Jobs::Job, reporter : Jobs::Reporter) : Nil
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

      def restart_domain(host : Host, vm : VM, reporter : Jobs::Reporter) : Nil
        info = host.domain(vm.name)
        unless info && info.state.up?
          reporter.log("#{vm.name} isn't running, so it wasn't restarted. Its saved settings apply when it next starts")
          return
        end
        reporter.phase("shutting down #{vm.name}")
        host.power(vm.name, HostTypes::PowerAction::Shutdown)
        unless wait_for_shut_off(host, vm.name, Service.shutdown_timeout)
          if vm.protected?
            wait_for_slow_shutdown(host, vm, reporter)
          else
            reporter.log("#{vm.name} didn't shut down in time, forcing it off")
            host.power(vm.name, HostTypes::PowerAction::ForceOff)
            raise Error.new("#{vm.name} didn't turn off even after being forced off") unless wait_for_shut_off(host, vm.name, Service.force_off_timeout)
          end
        end
        reporter.phase("starting #{vm.name}")
        host.power(vm.name, HostTypes::PowerAction::Start)
        Hotdish.db.writer.exec("UPDATE vm_disks SET pending_start = 0, updated_at = unixepoch() WHERE vm_id = ?", vm.id)
      end

      private def wait_for_slow_shutdown(host : Host, vm : VM, reporter : Jobs::Reporter) : Nil
        reporter.phase("waiting for #{vm.name} to finish shutting down")
        reporter.log("#{vm.name} is taking a while to shut down. it's protected, so hot dish won't force it off. it starts again as soon as it's off")
        return if wait_for_shut_off(host, vm.name, Service.slow_shutdown_timeout)
        waited = (Service.shutdown_timeout + Service.slow_shutdown_timeout).total_minutes.round.to_i
        raise ProtectedError.new("#{vm.name} didn't shut down within #{waited} minutes and it's protected, so it wasn't forced off. If it turns off later, start it from its page. Its saved settings apply then")
      end

      private def wait_for_shut_off(host : Host, name : String, timeout : Time::Span) : Bool
        ShutdownWait.new(host, name, timeout).call { sleep Service.poll_interval }
      end
    end
  end
end
