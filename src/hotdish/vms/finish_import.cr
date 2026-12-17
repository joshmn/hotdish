module Hotdish
  module VMs
    class FinishImport
      def import_fallback(vm_id : Int64) : String?
        Hotdish.db.reader.query_one?("SELECT import_fallback FROM vms WHERE id = ?", vm_id, as: String?)
      end

      def finish_import(host : Host, vm : VM, fallback : String, reporter : Jobs::Reporter) : Nil
        if host.domain(vm.name).try(&.state.up?)
          RestartJob.new.restart_domain(host, vm, reporter)
        else
          reporter.phase("starting #{vm.name}")
          host.power(vm.name, HostTypes::PowerAction::Start)
        end
        reporter.phase("waiting for #{vm.name} to come back on Hot Dish's setup")
        if agent_back?(host, vm.name)
          Hotdish.db.writer.exec("UPDATE vms SET import_fallback = NULL WHERE id = ?", vm.id)
          reporter.log("#{vm.name} came back on Hot Dish's setup, it's fully brought in")
          return
        end
        reporter.log("#{vm.name} didn't come back with its guest agent, putting its old setup back")
        host.import_revert(vm.name, fallback)
        Hotdish.db.writer.exec("UPDATE vms SET import_fallback = NULL WHERE id = ?", vm.id)
        GuestProtection.new.protect(host, vm, reporter)
        raise Error.new("#{vm.name} didn't come back on Hot Dish's setup, so it's running the setup it came with again. Its console in Hot Dish won't work until that's sorted out")
      end

      private def agent_back?(host : Host, name : String) : Bool
        deadline = Time.instant + Service.import_agent_wait
        loop do
          lost = nil
          begin
            return true if host.agent_ping(name)
          rescue error : Host::Error
            lost = error
          end
          if Time.instant >= deadline
            return false unless lost
            raise Error.new("Hot Dish lost contact with #{host.name} while it waited for #{name}, so nothing was undone. Restart #{name} from its page once #{host.name} is back: #{lost.message}")
          end
          sleep Service.poll_interval
        end
      end
    end
  end
end
