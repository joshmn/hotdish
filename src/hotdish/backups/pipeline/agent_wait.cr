module Hotdish
  module Backups
    module Pipeline
      class AgentWait
        def maybe_wait_for_agent(request : HostTypes::RestoreRequest, name : String, reporter : Jobs::Reporter) : Nil
          if request.wait_for_agent
            wait_for_agent(name, request.virt_type, reporter)
          else
            reporter.log("not waiting for the guest agent, #{request.source_vm_name} never had one that answered")
          end
        end

        private def wait_for_agent(name : String, virt_type : String, reporter : Jobs::Reporter) : Nil
          timeout = Backups.ping_timeout(virt_type)
          reporter.phase("waiting for guest agent")
          deadline = Time.instant + timeout
          while Time.instant < deadline
            reporter.check_cancelled!
            state = Virsh.state(name)
            if state.nil? || state.in?("shut off", "crashed")
              raise Error.new("#{name} stopped while Hot Dish was waiting for the guest agent (#{state || "gone"})")
            end
            if Virsh.agent_ping(name)
              reporter.log("guest agent answered")
              return
            end
            sleep Tools.ping_interval
          end
          raise Error.new("the guest agent didn't answer within #{timeout.total_minutes.to_i} minutes")
        end
      end
    end
  end
end
