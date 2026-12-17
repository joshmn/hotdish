module Hotdish
  module VMs
    class GuestScriptRun
      def run_saved_scripts(host : Host, vm : VM, scripts : Array(Script), actor : Audit::Actor, reporter : Jobs::Reporter) : Nil
        details = {"scripts" => scripts.map(&.name).join(", ")}
        Audit.track("vm.ran_scripts", actor, vm.name, details) do
          scripts.each_with_index do |script, index|
            reporter.check_cancelled!
            run_saved_script(host, vm, script, index + 1, scripts.size, reporter)
          end
          reporter.log("all #{scripts.size == 1 ? "1 script" : "#{scripts.size} scripts"} finished on #{vm.name}")
        end
      end

      private def run_saved_script(host : Host, vm : VM, script : Script, number : Int32, total : Int32, reporter : Jobs::Reporter) : Nil
        path = "/root/hotdish-run-#{number}.sh"
        reporter.phase("running script #{number} of #{total} (#{script.name})")
        result = begin
          host.write_file(vm.name, path, script.body, 0o700)
          host.exec(vm.name, ["timeout", "--kill-after=10", Service.script_seconds.to_s, "/bin/bash", path], timeout: Service.script_exec_cap)
        rescue error : Host::Error
          raise Error.new("#{script.name} couldn't run on #{vm.name}: #{error.message}")
        ensure
          remove_script_file(host, vm, path, reporter)
        end
        log_output(result.stdout, reporter)
        log_output(result.stderr, reporter)
        if result.timed_out || result.exit_code == 124
          raise Error.new("#{script.name} took longer than #{Service.script_seconds // 60} minutes and was stopped")
        end
        raise Error.new("#{script.name} failed with exit code #{result.exit_code}") unless result.success?
        reporter.log("#{script.name} finished")
      end

      private def remove_script_file(host : Host, vm : VM, path : String, reporter : Jobs::Reporter) : Nil
        host.exec(vm.name, ["rm", "-f", path], timeout: 30.seconds)
      rescue error : Host::Error
        reporter.log("couldn't remove #{path} from #{vm.name}: #{error.message}")
      end

      private def log_output(text : String, reporter : Jobs::Reporter) : Nil
        lines = text.scrub.lines
        lines.first(Service::SCRIPT_LOG_LINES).each { |line| reporter.log(line) }
        hidden = lines.size - Service::SCRIPT_LOG_LINES
        reporter.log("#{hidden} more lines, not shown here") if hidden > 0
      end
    end
  end
end
