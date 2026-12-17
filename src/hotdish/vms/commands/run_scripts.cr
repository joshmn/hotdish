module Hotdish
  module VMs
    module Commands
      class RunScripts
        def initialize(@vm : VM, @script_ids : Array(Int64), @actor : Audit::Actor)
        end

        def call : Int64
          vm = @vm
          raise ValidationError.new("pick at least one script to run") if @script_ids.empty?
          scripts = Scripts.ordered(@script_ids)
          details = {"scripts" => scripts.map(&.name).join(", ")}
          Service.guarded(vm, @actor, "vm.run_scripts", details) do |current|
            host = Service.host_for(current)
            ensure_running!(host, current)
            Service.enqueue_claimed("vm.run_scripts", host, current.id, current.name, @actor, details) do |reporter|
              GuestScriptRun.new.run_saved_scripts(host, current, scripts, @actor, reporter)
            end
          end
        end

        private def ensure_running!(host : Host, vm : VM) : Nil
          info = host.domain(vm.name)
          raise Error.new("#{vm.name} isn't running. Start it, then run the scripts") unless info && info.state.up?
        end
      end
    end
  end
end
