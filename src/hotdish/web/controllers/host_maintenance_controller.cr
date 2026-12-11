require "./host_resource_controller"
require "../../host_hardening"
require "../../remote/controller"
require "../forms/hardening_choices"

module Hotdish
  module Web
    module Controllers
      class HostMaintenanceController < HostResourceController
        def self.routes : Nil
          Amber::Server.router.draw :web do
            route :post, "/hosts/:id/upgrade", HostMaintenanceController, :upgrade
            route :post, "/hosts/:id/tailscale-ssh", HostMaintenanceController, :tailscale_ssh
            route :post, "/hosts/:id/vm-firewalls", HostMaintenanceController, :vm_firewalls
            route :post, "/hosts/:id/harden", HostMaintenanceController, :harden_now
            route :post, "/hosts/:id/harden/undo", HostMaintenanceController, :undo_hardening
            route :post, "/hosts/:id/hardening-choices", HostMaintenanceController, :save_choices
          end
        end

        def harden_now : String?
          harden(undo: false)
        end

        def undo_hardening : String?
          harden(undo: true)
        end

        def harden(undo : Bool) : String?
          row = find()
          return redirect_with(context, "/hosts", "error", "That host doesn't exist.") unless row
          path = Presenters::HostPresenter.path(row.id, "security")
          if undo
            typed = (RequestData.form(context)["confirm_name"]? || "").strip
            return redirect_with(context, path, "error", "Type #{row.name} to confirm undoing the hardening.") unless typed == row.name
          end
          return redirect_with(context, path, "error", "#{row.name} isn't connected right now.") unless Hotdish::Hosts.get?(row.id)
          if running = Hotdish::HostHardening.running_job(row.id)
            return redirect_with(context, "/jobs/#{running}", "info", "#{row.name} already has a hardening job running. Follow along below.")
          end
          if !undo && (checks = Hotdish::HostHardening.cached(row.id)) && !Hotdish::HostHardening::Checklist.current?(checks)
            return redirect_with(context, path, "error", Presenters::VMPresenter.sentence(Hotdish::HostHardening.outdated_message(row.name)))
          end
          if !undo && !Hotdish::HostHardening::Policy.effective(row.id).factory? && !Hotdish::HostHardening.choices_supported?(row.id)
            return redirect_with(context, path, "error", Presenters::VMPresenter.sentence(Hotdish::HostHardening::Choices.update_message(row.name)))
          end
          job_id = undo ? Hotdish::HostHardening.undo(row.id, row.name, actor(context)) : Hotdish::HostHardening.harden(row.id, row.name, actor(context))
          redirect_with(context, "/jobs/#{job_id}", "success", undo ? "Undoing the hardening on #{row.name}." : "Hardening #{row.name}. Follow along below.")
        end

        def save_choices : String?
          row = find()
          return redirect_with(context, "/hosts", "error", "That host doesn't exist.") unless row
          path = Presenters::HostPresenter.path(row.id, "security")
          policy = Hotdish::HostHardening::Policy
          begin
            overrides = Forms::HardeningChoices.parse(RequestData.form(context))
            choices = policy.resolve(policy.defaults, overrides, row.tailscale, row.local? ? policy.agent_port_for_local : 0)
            choices.validate!(row.tailscale)
          rescue error : Hotdish::HostHardening::ChoiceError
            return redirect_with(context, path, "error", Presenters::VMPresenter.sentence(error.message || "Those choices conflict with each other."))
          end
          unless choices.factory? || Hotdish::HostHardening.choices_supported?(row.id)
            return redirect_with(context, path, "error", Presenters::VMPresenter.sentence(Hotdish::HostHardening::Choices.update_message(row.name)))
          end
          job_id = Hotdish::HostHardening.save_choices(row.id, row.name, overrides, actor(context))
          if job_id
            redirect_with(context, "/jobs/#{job_id}", "success", "Saved. Applying the new choices to #{row.name}. If the panel can't reach the host afterwards, the change rolls back on its own.")
          else
            redirect_with(context, path, "success", Hotdish::HostHardening.hardened?(row.id) ? "Saved. Press Apply to push the new choices to #{row.name}." : "Saved. Harden will use these choices on #{row.name}.")
          end
        end

        def tailscale_ssh : String?
          row = find()
          return redirect_with(context, "/hosts", "error", "That host doesn't exist.") unless row
          path = Presenters::HostPresenter.path(row.id, "security")
          live = Hotdish::Hosts.get?(row.id)
          return redirect_with(context, path, "error", "#{row.name} isn't connected right now.") unless live
          turn_on = RequestData.form(context)["on"]? == "1"
          state = live.set_tailscale_ssh(turn_on)
          Hotdish::HostCache.store_tailscale_ssh(row.id, state)
          Hotdish::Audit.record("host.tailscale_ssh", actor(context), target: row.name, details: {"on" => turn_on.to_s})
          message = state == "on" ? "Tailscale SSH is on for #{row.name}. From your tailnet: ssh root@#{row.connected_from || row.name}" : "Tailscale SSH is off for #{row.name}."
          redirect_with(context, path, "success", message)
        rescue error : Host::Error | Remote::Error
          redirect_with(context, row ? Presenters::HostPresenter.path(row.id, "security") : "/hosts", "error", Presenters::VMPresenter.sentence(error.message || "couldn't change Tailscale SSH"))
        end

        def vm_firewalls : String?
          row = find()
          return redirect_with(context, "/hosts", "error", "That host doesn't exist.") unless row
          path = Presenters::HostPresenter.path(row.id, "security")
          live = Hotdish::Hosts.get?(row.id)
          return redirect_with(context, path, "error", "#{row.name} isn't connected right now.") unless live
          turn_on = RequestData.form(context)["on"]? == "1"
          state = live.set_vm_firewalls(turn_on)
          Hotdish::Audit.record("host.vm_firewalls", actor(context), target: row.name, details: {"on" => turn_on.to_s})
          message = state == "on" ? "VM firewalls are on for #{row.name}. Every VM's traffic on #{row.name} now goes through its firewall. Watch your VMs for a few minutes, and turn this off if any of them stop answering." : "VM firewalls are off for #{row.name}. VM traffic no longer goes through its firewall."
          redirect_with(context, path, "success", message)
        rescue error : Host::Error | Remote::Error
          redirect_with(context, row ? Presenters::HostPresenter.path(row.id, "security") : "/hosts", "error", Presenters::VMPresenter.sentence(error.message || "couldn't change VM firewalls"))
        end

        def upgrade : String?
          row = find()
          return redirect_with(context, "/hosts", "error", "That host doesn't exist.") unless row
          return redirect_with(context, "/hosts", "error", "The local host runs the panel's own binary, so it upgrades when the panel does.") if row.local?
          job_id = Remote::Controller.upgrade_agent(row.id, actor(context))
          redirect_with(context, "/jobs/#{job_id}", "success", "Updating the agent on #{row.name}. Follow along below.")
        rescue error : Host::Error | Remote::Error
          redirect_with(context, "/hosts", "error", error.message || "Couldn't start the agent upgrade.")
        end
      end
    end
  end
end
