module Hotdish
  module VMs
    module Commands
      class RunCommand
        def initialize(@vm : VM, @command : String, @actor : Audit::Actor)
        end

        def call : HostTypes::ExecResult
          command = @command
          vm = @vm
          raise ValidationError.new("type a command to run") if command.strip.empty?
          name = vm.name
          begin
            current = Repo.find!(vm.id)
            name = current.name
            Service.ensure_ready!(current)
            result = Service.host_for(current).exec(current.name, ["/bin/bash", "-lc", command])
          rescue error : Error | Host::Error
            Audit.record("vm.run_command", @actor, name, {"command" => command, "error" => error.message.to_s}, Audit::Result::Failed)
            raise error.is_a?(Error) ? error : Error.new("couldn't run the command on #{name}: #{error.message}")
          end
          output = result.stdout + result.stderr
          Audit.record("vm.run_command", @actor, name, {
            "command"   => command,
            "exit_code" => result.exit_code.to_s,
            "timed_out" => result.timed_out.to_s,
            "output"    => truncate(output, Service::OUTPUT_LIMIT),
          }, result.success? ? Audit::Result::Ok : Audit::Result::Failed)
          result
        end

        private def truncate(text : String, limit : Int32) : String
          return text if text.bytesize <= limit
          text.byte_slice(0, limit).scrub
        end
      end
    end
  end
end
