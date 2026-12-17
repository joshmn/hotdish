module Hotdish
  module VMs
    module Commands
      class BootRescue
        def initialize(@vm : VM, @actor : Audit::Actor)
        end

        def call : Int64
          vm = @vm
          details = {} of String => String
          Service.guarded(vm, @actor, "vm.rescue_boot", details, ready: false) do |current|
            session = RescueRepository.new.in_rescue!(current)
            host = Service.host_for(current)
            password = RescueRepository.new.password(current.id) || raise Error.new("the rescue password for #{current.name} is missing. Leave rescue, then start it again")
            spec = RescueSystem.new.build_spec(current, host, RescueSystem.new.rescue_image(current, host), password)
            RescueRepository.new.set_phase(current.id, "booting")
            begin
              job_id = Service.enqueue_claimed("vm.rescue_boot", host, current.id, current.name, @actor, {} of String => String) do |reporter|
                run_boot(host, current, spec, @actor, reporter)
              end
            rescue error
              RescueRepository.new.set_phase(current.id, session.phase)
              raise error
            end
            details["job_id"] = job_id.to_s
            job_id
          end
        end

        private def run_boot(host : Host, vm : VM, spec : HostTypes::RescueSpec, actor : Audit::Actor, reporter : Jobs::Reporter) : Nil
          host.rescue_boot(vm.name, spec, reporter)
          RescueRepository.new.set_phase(vm.id, "ready")
          Audit.record("vm.rescue_booted", actor, vm.name)
        rescue error
          message = error.is_a?(Jobs::Cancelled) ? "cancelled" : error.message.to_s
          RescueRepository.new.set_phase(vm.id, "stuck", "the rescue system didn't start again: #{message}")
          Audit.record("vm.rescue_booted", actor, vm.name, {"error" => message}, Audit::Result::Failed)
          raise error
        end
      end
    end
  end
end
