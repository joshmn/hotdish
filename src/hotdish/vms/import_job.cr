module Hotdish
  module VMs
    class ImportJob
      def run_imports(host : Host, rows : Array({Import::Candidate, Int64}), actor : Audit::Actor, restart_at : Time?, reporter : Jobs::Reporter) : Nil
        failed = [] of String
        rows.each do |candidate, vm_id|
          reporter.check_cancelled!
          begin
            run_import(host, candidate, vm_id, actor, restart_at, reporter)
          rescue error : Jobs::Cancelled
            raise error
          rescue error
            failed << candidate.name
            reporter.log("couldn't bring in #{candidate.name}: #{error.message}")
            CreateReservation.new.abort_create(vm_id)
            Audit.record("vm.imported", actor, candidate.name, {"error" => error.message.to_s}, Audit::Result::Failed)
          end
        end
        raise Error.new("couldn't bring in #{failed.join(", ")}") unless failed.empty?
      rescue error : Jobs::Cancelled
        rows.each { |entry| CreateReservation.new.abort_create(entry[1]) if Repo.find?(entry[1]).try(&.provisioning?) }
        raise error
      end

      private def run_import(host : Host, candidate : Import::Candidate, vm_id : Int64, actor : Audit::Actor, restart_at : Time?, reporter : Jobs::Reporter) : Nil
        reporter.phase("bringing in #{candidate.name}")
        take_over(vm_id, host.import_domain(ImportInventory.new.import_spec(host, candidate), reporter))
        settle_in(host, Repo.find!(vm_id), actor, restart_at, reporter)
      end

      def take_over(vm_id : Int64, fallback : String) : Nil
        Hotdish.db.transaction do |conn|
          conn.exec("UPDATE vms SET import_fallback = ?, status = 'ready', updated_at = unixepoch() WHERE id = ?", fallback, vm_id)
          conn.exec("UPDATE ips SET state = 'used', updated_at = unixepoch() WHERE vm_id = ? AND state = 'reserved'", vm_id)
        end
      end

      def settle_in(host : Host, vm : VM, actor : Audit::Actor, restart_at : Time?, reporter : Jobs::Reporter) : Nil
        name = vm.name
        GuestProtection.new.guest_step(name, "add Hot Dish's SSH key", reporter) { add_panel_key(host, vm) }
        Repo.publish_state(vm.id)
        GuestInfo.new.refresh_guest_info(vm)
        Audit.record("vm.imported", actor, name, {"host" => host.name, "addresses" => IpPool.addresses_for(vm.id).map(&.address).join(", ")})
        reporter.log("#{name} keeps its own network settings, take them over from its Network tab if you want hot dish to run them")
        if at = restart_at
          Restarts.store(vm.id, Math.max(at, Time.utc + 1.minute), actor)
          reporter.log("#{name} is in Hot Dish. It restarts onto Hot Dish's setup at #{at.to_utc.to_rfc3339}")
        else
          reporter.log("#{name} is in Hot Dish. It runs fine as it is. A restart whenever it suits you moves it onto Hot Dish's setup")
        end
      rescue error
        Log.warn(exception: error) { "couldn't finish bringing in #{vm.name}: #{error.message}" }
        reporter.log("#{vm.name} is in Hot Dish, but a finishing step didn't work: #{error.message}")
      end

      private def add_panel_key(host : Host, vm : VM) : Nil
        raise Error.new("no login user was picked") if vm.username.empty?
        result = host.exec(vm.name, ["/bin/sh", "-c", GuestScripts::SSHKeys::ADD_PANEL_KEY, "hotdish", vm.username], Keys.ssh_public_key, 30.seconds)
        raise Error.new(result.stderr.strip.presence || "exit #{result.exit_code}") unless result.success?
      end
    end
  end
end
