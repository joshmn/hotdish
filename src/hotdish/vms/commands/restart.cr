module Hotdish
  module VMs
    module Commands
      class Restart
        def initialize(@vm : VM, @actor : Audit::Actor, @reason : String = "pending changes", @extra : Hash(String, String) = {} of String => String)
        end

        def call : Int64
          reason = @reason
          vm = @vm
          Service.guarded(vm, @actor, "vm.restart_requested", {"reason" => reason}.merge(@extra)) do |current|
            RestartJob.new.enqueue_restart(Service.host_for(current), current, @actor, reason, @extra)
          end
        end
      end
    end
  end
end
