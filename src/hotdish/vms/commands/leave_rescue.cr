module Hotdish
  module VMs
    module Commands
      class LeaveRescue
        def initialize(@vm : VM, @actor : Audit::Actor)
        end

        def call : Int64
          vm = @vm
          details = {} of String => String
          Service.guarded(vm, @actor, "vm.rescue_leave", details, ready: false) do |current|
            session = RescueRepository.new.in_rescue!(current)
            host = Service.host_for(current)
            saved = Hotdish.db.reader.query_one?("SELECT domain_xml FROM vm_rescues WHERE vm_id = ?", current.id, as: String?)
            RescueRepository.new.set_phase(current.id, "leaving")
            begin
              job_id = Service.enqueue_claimed("vm.rescue_leave", host, current.id, current.name, @actor, {} of String => String) do |reporter|
                run_leave(host, current, saved, @actor, reporter)
              end
            rescue error
              RescueRepository.new.set_phase(current.id, session.phase)
              raise error
            end
            details["job_id"] = job_id.to_s
            job_id
          end
        end

        private def run_leave(host : Host, vm : VM, saved : String?, actor : Audit::Actor, reporter : Jobs::Reporter) : Nil
          host.rescue_leave(vm.name, saved, true, reporter)
          Hotdish.db.transaction do |conn|
            conn.exec("DELETE FROM vm_rescues WHERE vm_id = ?", vm.id)
            conn.exec("UPDATE vms SET desired_state = 'running', updated_at = unixepoch() WHERE id = ?", vm.id)
          end
          Repo.publish_state(vm.id)
          reporter.log("#{vm.name} left rescue mode and is starting from its own disk")
          Audit.record("vm.rescue_left", actor, vm.name)
        rescue error
          message = error.is_a?(Jobs::Cancelled) ? "cancelled" : error.message.to_s
          RescueRepository.new.set_phase(vm.id, "stuck", "leaving rescue didn't finish: #{message}")
          Audit.record("vm.rescue_left", actor, vm.name, {"error" => message}, Audit::Result::Failed)
          raise error
        end
      end
    end
  end
end
