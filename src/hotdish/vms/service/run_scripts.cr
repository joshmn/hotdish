require "../service"

module Hotdish
  module VMs
    module Service
      SCRIPT_LOG_LINES = 2000

      class_property script_seconds : Int32 = 570
      class_property script_exec_cap : Time::Span = 10.minutes

      def self.run_scripts(vm : VM, script_ids : Array(Int64), actor : Audit::Actor) : Int64
        raise ValidationError.new("pick at least one script to run") if script_ids.empty?
        scripts = Scripts.ordered(script_ids)
        details = {"scripts" => scripts.map(&.name).join(", ")}
        guarded(vm, actor, "vm.run_scripts", details) do |current|
          host = host_for(current)
          ensure_running!(host, current)
          enqueue_claimed("vm.run_scripts", host, current.id, current.name, actor, details) do |reporter|
            run_saved_scripts(host, current, scripts, actor, reporter)
          end
        end
      end

      private def self.ensure_running!(host : Host, vm : VM) : Nil
        info = host.domain(vm.name)
        raise Error.new("#{vm.name} isn't running. Start it, then run the scripts") unless info && info.state.up?
      end

      private def self.run_saved_scripts(host : Host, vm : VM, scripts : Array(Script), actor : Audit::Actor, reporter : Jobs::Reporter) : Nil
        details = {"scripts" => scripts.map(&.name).join(", ")}
        begin
          scripts.each_with_index do |script, index|
            reporter.check_cancelled!
            run_saved_script(host, vm, script, index + 1, scripts.size, reporter)
          end
          reporter.log("all #{scripts.size == 1 ? "1 script" : "#{scripts.size} scripts"} finished on #{vm.name}")
          Audit.record("vm.ran_scripts", actor, vm.name, details)
        rescue error
          Audit.record("vm.ran_scripts", actor, vm.name, details.merge({"error" => error.message.to_s}), Audit::Result::Failed)
          raise error
        end
      end

      private def self.run_saved_script(host : Host, vm : VM, script : Script, number : Int32, total : Int32, reporter : Jobs::Reporter) : Nil
        path = "/root/hotdish-run-#{number}.sh"
        reporter.phase("running script #{number} of #{total} (#{script.name})")
        result = begin
          host.write_file(vm.name, path, script.body, 0o700)
          host.exec(vm.name, ["timeout", "--kill-after=10", script_seconds.to_s, "/bin/bash", path], timeout: script_exec_cap)
        rescue error : Host::Error
          raise Error.new("#{script.name} couldn't run on #{vm.name}: #{error.message}")
        ensure
          remove_script_file(host, vm, path, reporter)
        end
        log_output(result.stdout, reporter)
        log_output(result.stderr, reporter)
        if result.timed_out || result.exit_code == 124
          raise Error.new("#{script.name} took longer than #{script_seconds // 60} minutes and was stopped")
        end
        raise Error.new("#{script.name} failed with exit code #{result.exit_code}") unless result.success?
        reporter.log("#{script.name} finished")
      end

      private def self.remove_script_file(host : Host, vm : VM, path : String, reporter : Jobs::Reporter) : Nil
        host.exec(vm.name, ["rm", "-f", path], timeout: 30.seconds)
      rescue error : Host::Error
        reporter.log("couldn't remove #{path} from #{vm.name}: #{error.message}")
      end

      private def self.log_output(text : String, reporter : Jobs::Reporter) : Nil
        lines = text.scrub.lines
        lines.first(SCRIPT_LOG_LINES).each { |line| reporter.log(line) }
        hidden = lines.size - SCRIPT_LOG_LINES
        reporter.log("#{hidden} more lines, not shown here") if hidden > 0
      end
    end
  end
end
