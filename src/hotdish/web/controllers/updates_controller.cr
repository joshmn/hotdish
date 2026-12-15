require "../controller"

module Hotdish
  module Web
    module Controllers
      class UpdatesController < Controller
        def self.routes : Nil
          Amber::Server.router.draw :web do
            route :get, "/system/updates", UpdatesController, :index
            route :head, "/system/updates", UpdatesController, :index
            route :post, "/system/updates/:host_id/upgrade", UpdatesController, :perform_upgrade
            route :post, "/system/updates/:host_id/reboot", UpdatesController, :perform_reboot
          end
        end

        def index : String
          local = Hotdish.db.reader.query_one?("SELECT id FROM hosts WHERE kind = 'local' ORDER BY id LIMIT 1", as: Int64) || 1_i64
          Web.redirect(context, "/hosts/#{local}/updates")
          ""
        end

        def perform_upgrade : String?
          host = host_for
          return redirect_with(context, "/hosts", "error", "That host isn't connected right now.") unless host
          if upgrade_job_active?(host.id)
            return redirect_with(context, updates_path(host.id), "error", "#{host.name} is already upgrading.")
          end
          who = actor(context)
          job_id = Hotdish::Jobs.enqueue("host.upgrade", host_id: host.id, actor: who, params: {host: host.name}, subject: Hotdish::Jobs::Subject.host(host.id, host.name)) do |reporter|
            host.apt_upgrade(reporter)
          end
          Hotdish::Audit.record("host.upgrade", who, target: host.name, details: {job_id: job_id})
          redirect_with(context, "/jobs", "success", "Upgrading #{host.name}. Job #{job_id} has the log.")
        end

        def perform_reboot : String?
          host = host_for
          return redirect_with(context, "/hosts", "error", "That host isn't connected right now.") unless host
          who = actor(context)
          unless (RequestData.form(context)["confirm"]? || "").strip == host.name
            return redirect_with(context, updates_path(host.id), "error", "Type #{host.name} to confirm the reboot.")
          end
          vms = restarting_vms(host.id)
          Hotdish::Audit.record("host.reboot", who, target: host.name, details: {vms: vms})
          begin
            host.reboot_host
          rescue error : Hotdish::Host::Error
            Hotdish::Audit.record("host.reboot", who, target: host.name, details: {error: error.message.to_s}, result: Hotdish::Audit::Result::Failed)
            return redirect_with(context, updates_path(host.id), "error", "Couldn't reboot #{host.name}: #{error.message}")
          end
          redirect_with(context, updates_path(host.id), "success", "Rebooting #{host.name}. It'll be offline for a few minutes.")
        end

        private def restarting_vms(host_id : Int64) : Array(String)
          Hotdish::VMs::Repo.for_host(host_id).select { |machine| machine.desired_state == "running" && machine.status == "ready" }.map(&.name).sort!
        end

        private def upgrade_job_active?(host_id : Int64) : Bool
          Hotdish.db.reader.query_one("SELECT COUNT(*) FROM jobs WHERE host_id = ? AND kind = 'host.upgrade' AND status IN ('queued', 'running')", host_id, as: Int64) > 0
        end

        private def updates_path(host_id : Int64) : String
          "/hosts/#{host_id}/updates"
        end

        private def host_for : Hotdish::Host?
          id = request.matched_route.params["host_id"]?.try(&.to_i64?)
          id ? Hotdish::Hosts.get?(id) : nil
        end
      end
    end
  end
end
