module Hotdish
  module VMs
    module Commands
      class Power
        def start(vm : VM, actor : Audit::Actor) : Nil
          power(vm, actor, "vm.start", HostTypes::PowerAction::Start, "running", false)
        end

        def stop(vm : VM, actor : Audit::Actor) : Nil
          power(vm, actor, "vm.stop", HostTypes::PowerAction::Shutdown, "stopped", true)
        end

        def force_off(vm : VM, actor : Audit::Actor) : Nil
          power(vm, actor, "vm.force_off", HostTypes::PowerAction::ForceOff, "stopped", true)
        end

        def reboot(vm : VM, actor : Audit::Actor) : Nil
          power(vm, actor, "vm.reboot", HostTypes::PowerAction::Reboot, nil, false)
        end

        private def power(vm : VM, actor : Audit::Actor, action : String, power_action : HostTypes::PowerAction, desired : String?, needs_unprotected : Bool) : Nil
          Service.guarded(vm, actor, action) do |current|
            if needs_unprotected && current.protected?
              raise ProtectedError.new("#{current.name} is protected, so it can't be #{action == "vm.stop" ? "stopped" : "forced off"}. Turn protection off first")
            end
            previous = current.desired_state
            Repo.set_desired_state(current.id, desired) if desired
            begin
              Service.host_for(current).power(current.name, power_action)
            rescue error
              Repo.set_desired_state(current.id, previous) if desired
              raise error
            end
            Hotdish.db.writer.exec("UPDATE vm_disks SET pending_start = 0 WHERE vm_id = ?", current.id) if power_action.start?
            Pending.refresh(current) if power_action.start? || power_action.force_off?
          end
        end
      end
    end
  end
end
