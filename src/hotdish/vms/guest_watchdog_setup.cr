module Hotdish
  module VMs
    class GuestWatchdogSetup
      def set_up_watchdog(host : Host, vm : VM, on : Bool, running : Bool) : Array(String)
        if GuestOs.iso?(vm) || GuestOs.profile_for(vm).nil?
          raise ValidationError.new("Hot Dish can only set up the watchdog in VMs it made from a cloud image, and #{vm.name} wasn't")
        end
        agent = running && host.agent_ping(vm.name)
        if on
          raise Error.new("Hot Dish sets up the watchdog from inside the VM, so #{vm.name} has to be running with its guest agent answering. Start it and try again") unless agent
          guest_shell(host, vm, "mkdir -p #{Service::WATCHDOG_DIRS}", "create the watchdog folders")
          host.write_file(vm.name, Service::WATCHDOG_CONFIG, GuestWatchdog::CONFIG, 0o644)
          host.write_file(vm.name, Service::WATCHDOG_SCRIPT, GuestWatchdog::SCRIPT, 0o755)
          host.write_file(vm.name, Service::WATCHDOG_UNIT, GuestWatchdog::UNIT, 0o644)
          guest_shell(host, vm, Service::WATCHDOG_ENABLE, "turn on the watchdog service")
          return [] of String
        end
        unless agent
          return ["#{vm.name}'s guest agent didn't answer, so the watchdog settings in the VM were left alone. They do nothing without the watchdog device"]
        end
        guest_shell(host, vm, Service::WATCHDOG_DISABLE, "remove the watchdog settings")
        [] of String
      end

      private def guest_shell(host : Host, vm : VM, script : String, what : String) : Nil
        result = host.exec(vm.name, ["/bin/sh", "-c", script], timeout: 60.seconds)
        return if result.success?
        detail = result.timed_out ? "timed out" : (result.stderr.strip.presence || "exit #{result.exit_code}")
        raise Error.new("couldn't #{what} inside #{vm.name}: #{detail}")
      end
    end
  end
end
