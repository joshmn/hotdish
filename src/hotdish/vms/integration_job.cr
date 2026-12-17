module Hotdish
  module VMs
    class IntegrationJob
      def audit_integration(action : String, actor : Audit::Actor, name : String, details : Hash(String, String), & : ->) : Nil
        begin
          yield
        rescue error
          Audit.record(action, actor, name, details.merge({"error" => error.message.to_s}), Audit::Result::Failed)
          raise error
        end
        Audit.record(action, actor, name, details)
      end

      def ensure_integration_running!(host : Host, vm : VM) : Nil
        info = host.domain(vm.name)
        raise Error.new("#{vm.name} isn't running. Start it and try again") unless info && info.state.up?
      end

      def run_integration(host : Host, vm : VM, integration : GuestIntegrations::Integration, script : String, files : Array(GuestIntegrations::StagedFile), secrets : Array(String), reporter : Jobs::Reporter, verb : String) : Nil
        stage = "/root/hotdish-integration-#{integration.id}"
        reporter.phase("#{verb} #{integration.title} on #{vm.name}")
        result = begin
          guest_check!(host.exec(vm.name, ["install", "-d", "-m", "0700", stage], timeout: 30.seconds), "couldn't create #{stage}")
          files.each { |file| host.write_file(vm.name, "#{stage}/#{file.name}", file.content, file.mode) }
          host.write_file(vm.name, "#{stage}/run.sh", script, 0o700)
          host.exec(vm.name, ["timeout", "--kill-after=10", Service.integration_seconds.to_s, "/bin/bash", "#{stage}/run.sh", stage], timeout: Service.integration_exec_cap)
        rescue error : Host::Error
          raise Error.new("#{integration.title} couldn't run on #{vm.name}: #{Shell.redact(error.message.to_s, secrets)}")
        ensure
          remove_stage(host, vm, stage, reporter)
        end
        log_integration_output(Shell.redact(result.stdout, secrets), reporter)
        log_integration_output(Shell.redact(result.stderr, secrets), reporter)
        if result.timed_out || result.exit_code == 124
          raise Error.new("#{verb} #{integration.title} took longer than #{Service.integration_seconds // 60} minutes and was stopped")
        end
        raise Error.new("#{verb} #{integration.title} failed with exit code #{result.exit_code}") unless result.success?
      end

      private def guest_check!(result : HostTypes::ExecResult, message : String) : Nil
        raise Host::Error.new("#{message}: #{result.stderr.strip}") unless result.success?
      end

      private def remove_stage(host : Host, vm : VM, stage : String, reporter : Jobs::Reporter) : Nil
        host.exec(vm.name, ["rm", "-rf", stage], timeout: 30.seconds)
      rescue error : Host::Error
        reporter.log("couldn't remove #{stage} from #{vm.name}: #{error.message}")
      end

      private def log_integration_output(text : String, reporter : Jobs::Reporter) : Nil
        lines = text.scrub.lines
        lines.first(Service::INTEGRATION_LOG_LINES).each { |line| reporter.log(line) }
        hidden = lines.size - Service::INTEGRATION_LOG_LINES
        reporter.log("#{hidden} more lines, not shown here") if hidden > 0
      end
    end
  end
end
