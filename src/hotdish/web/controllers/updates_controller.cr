require "../../hosts/commands/upgrade_packages"
require "../../hosts/commands/reboot"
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
          job_id = Hosts::Commands::UpgradePackages.new(host, actor(context)).call
          unless job_id
            return redirect_with(context, updates_path(host.id), "error", "#{host.name} is already upgrading.")
          end
          redirect_with(context, "/jobs", "success", "Upgrading #{host.name}. Job #{job_id} has the log.")
        end

        def perform_reboot : String?
          host = host_for
          return redirect_with(context, "/hosts", "error", "That host isn't connected right now.") unless host
          who = actor(context)
          unless (RequestData.form(context)["confirm"]? || "").strip == host.name
            return redirect_with(context, updates_path(host.id), "error", "Type #{host.name} to confirm the reboot.")
          end
          begin
            Hosts::Commands::Reboot.new(host, who).call
          rescue error : Hotdish::Host::Error
            return redirect_with(context, updates_path(host.id), "error", "Couldn't reboot #{host.name}: #{error.message}")
          end
          redirect_with(context, updates_path(host.id), "success", "Rebooting #{host.name}. It'll be offline for a few minutes.")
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
