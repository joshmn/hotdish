module Hotdish
  module VMs
    module Commands
      class EnterRescue
        def initialize(@vm : VM, @stop : Bool, @actor : Audit::Actor)
        end

        def call : Int64
          stop = @stop
          vm = @vm
          details = {"stop" => stop.to_s}
          Service.guarded(vm, @actor, "vm.rescue", details) do |current|
            raise Error.new("#{current.name} is moving to another host. Try rescue once the move finishes") if Moving.active?(current.id)
            RescueSteps.refusal(current).try { |reason| raise ValidationError.new(reason) }
            host = Service.host_for(current)
            image = RescueSystem.new.rescue_image(current, host)
            info = host.domain(current.name) || raise Error.new("#{current.name} isn't defined on #{host.name}, so there's nothing to rescue")
            running = !info.state.shut_off? && !info.state.crashed?
            if running && !stop
              raise ValidationError.new("#{current.name} is running. Hot Dish has to shut it down before it boots the rescue system, so confirm the shutdown first")
            end
            if running && current.protected?
              raise ProtectedError.new("#{current.name} is protected, so Hot Dish won't shut it down for rescue. Turn protection off first, or shut it down from inside the VM")
            end
            raise Error.new("a backup of #{current.name} is running. Wait for it to finish, then try rescue again") if RescueRepository.new.backup_running?(current.id)
            password = RescueSystem.new.new_password
            spec = RescueSystem.new.build_spec(current, host, image, password)
            Hotdish.db.transaction do |conn|
              conn.exec("DELETE FROM vm_rescues WHERE vm_id = ?", current.id)
              conn.exec(
                "INSERT INTO vm_rescues (vm_id, phase, password, was_running, started_by) VALUES (?, 'entering', ?, ?, ?)",
                current.id, Hotdish.secret_box.encrypt(password), running ? 1 : 0, @actor.name
              )
              conn.exec("UPDATE vms SET updated_at = unixepoch() WHERE id = ?", current.id)
            end
            Repo.publish_state(current.id)
            details["image"] = image.name
            details["was_running"] = running.to_s
            begin
              job_id = Service.enqueue_claimed("vm.rescue", host, current.id, current.name, @actor, {"was_running" => running.to_s, "image" => image.name}) do |reporter|
                run_enter(host, current, spec, running, @actor, reporter)
              end
            rescue error
              RescueRepository.new.forget(current.id)
              raise error
            end
            details["job_id"] = job_id.to_s
            job_id
          end
        end

        private def run_enter(host : Host, vm : VM, spec : HostTypes::RescueSpec, was_running : Bool, actor : Audit::Actor, reporter : Jobs::Reporter) : Nil
          begin
            stop_for_rescue(host, vm, reporter) if was_running
            xml = host.rescue_enter(vm.name, spec, reporter)
            Hotdish.db.writer.exec("UPDATE vm_rescues SET phase = 'ready', domain_xml = ?, error = NULL, updated_at = unixepoch() WHERE vm_id = ?", xml, vm.id)
            Repo.publish_state(vm.id)
            reporter.log("#{vm.name} is in rescue mode. Its own disk is #{Rescue::DISK_DEVICE} inside the rescue system")
            Audit.record("vm.rescued", actor, vm.name, {"image" => spec.image.name})
          rescue error
            message = error.is_a?(Jobs::Cancelled) ? "cancelled" : error.message.to_s
            reporter.log("the rescue system didn't start: #{message}")
            Audit.record("vm.rescued", actor, vm.name, {"error" => message}, Audit::Result::Failed)
            roll_back(host, vm, was_running, message, reporter)
            raise error
          end
        end

        private def roll_back(host : Host, vm : VM, was_running : Bool, message : String, reporter : Jobs::Reporter) : Nil
          reporter.phase("putting #{vm.name} back the way it was")
          host.rescue_leave(vm.name, nil, was_running, reporter)
          RescueRepository.new.forget(vm.id)
          reporter.log(was_running ? "#{vm.name} is back on its own disk and starting" : "#{vm.name} is back on its own disk and stays off")
        rescue error
          reporter.log("couldn't put #{vm.name} back: #{error.message}. Use Leave rescue to try again")
          RescueRepository.new.set_phase(vm.id, "stuck", "the rescue system didn't start: #{message}. Putting #{vm.name} back also failed: #{error.message}")
        end

        private def stop_for_rescue(host : Host, vm : VM, reporter : Jobs::Reporter) : Nil
          reporter.phase("shutting down #{vm.name}")
          host.power(vm.name, HostTypes::PowerAction::Shutdown)
          return if wait_for_off(host, vm.name, Service.shutdown_timeout)
          reporter.log("#{vm.name} didn't shut down within #{Service.shutdown_timeout.total_seconds.to_i} seconds, so Hot Dish is turning it off")
          host.power(vm.name, HostTypes::PowerAction::ForceOff)
          raise Error.new("#{vm.name} didn't turn off, so Hot Dish didn't start the rescue system") unless wait_for_off(host, vm.name, Service.force_off_timeout)
        end

        private def wait_for_off(host : Host, name : String, timeout : Time::Span) : Bool
          ShutdownWait.new(host, name, timeout, allow_crashed: true).call { sleep Service.poll_interval }
        end
      end
    end
  end
end
