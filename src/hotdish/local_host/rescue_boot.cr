module Hotdish
  class LocalHost < Host
    class RescueBoot
      def initialize(@host : LocalHost)
      end

      def start_rescue(name : String, spec : HostTypes::RescueSpec, original : String, nonce : String, reporter : Jobs::Reporter) : Nil
        reporter.phase("starting the rescue system")
        Virsh.run!(["start", name])
        wait_for_rescue(name, spec, nonce, reporter)
        RescueDisk.new.attach_rescue_disk(name, original, reporter)
      end

      private def wait_for_rescue(name : String, spec : HostTypes::RescueSpec, nonce : String, reporter : Jobs::Reporter) : Nil
        timeout = @host.rescue_wait_override || LocalHost.agent_timeout(@host.resolve_virt_type(spec.virt_type))
        marker = "#{RESCUE_MARKER}#{nonce}"
        started = Time.instant
        last_log = started
        restarts = 0
        reporter.phase("waiting for the rescue system to start")
        loop do
          reporter.check_cancelled!
          raise Error.new("Hot Dish is shutting down") if Runtime.stopping?
          if rescue_console(name).includes?(marker)
            reporter.log("the rescue system is up")
            return
          end
          unless @host.inventory.domain_up?(name)
            raise Error.new("the rescue system powered off before it finished starting. The console log shows what it printed") if restarts >= Provisioner::MAX_DOMAIN_RESTARTS
            restarts += 1
            reporter.log("the rescue system restarted while starting up, which the firmware does once on a first boot. Starting it again (#{restarts} of #{Provisioner::MAX_DOMAIN_RESTARTS})")
            Virsh.run!(["start", name])
          end
          now = Time.instant
          if now - started >= timeout
            reporter.log("the rescue system didn't report ready within #{timeout.total_minutes.to_i} minutes, so #{name}'s disk is being attached anyway. Check the console")
            return
          end
          if now - last_log >= @host.progress_interval
            last_log = now
            reporter.log("still waiting on the rescue system (#{(now - started).total_seconds.to_i}s of #{timeout.total_seconds.to_i}s)")
          end
          sleep @host.poll_interval
        end
      end

      private def rescue_console(name : String) : String
        @host.console_log(name, RESCUE_CONSOLE_TAIL)
      rescue Error
        ""
      end
    end
  end
end
