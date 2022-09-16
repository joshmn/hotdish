require "kemal"
require "../helpers"
require "../auth_handler"

module Hotdish
  module Web
    module Routes
      module Updates
        extend Helpers

        record HostView, host : Hotdish::Host, updates : HostTypes::PendingUpdates?, error : String?, restarting : Array(String), upgrading : Bool

        def self.draw : Nil
          get "/system/updates" do |env|
            page(env)
          end

          post "/system/updates/:host_id/upgrade" do |env|
            upgrade(env)
          end

          post "/system/updates/:host_id/reboot" do |env|
            reboot(env)
          end
        end

        def self.restarting_vms(host_id : Int64) : Array(String)
          Hotdish::VMs::Repo.for_host(host_id).select { |machine| machine.desired_state == "running" && machine.status == "ready" }.map(&.name).sort!
        end

        def self.upgrade_job_active?(host_id : Int64) : Bool
          Hotdish.db.reader.query_one("SELECT COUNT(*) FROM jobs WHERE host_id = ? AND kind = 'host.upgrade' AND status IN ('queued', 'running')", host_id, as: Int64) > 0
        end

        def self.host_views : Array(HostView)
          Hotdish::Hosts.all.sort_by(&.id).map do |host|
            updates = nil
            error = nil
            begin
              updates = host.pending_updates
            rescue exception : Hotdish::Host::Error
              error = exception.message || "could not read updates"
            end
            HostView.new(host, updates, error, restarting_vms(host.id), upgrade_job_active?(host.id))
          end
        end

        def self.page(env : HTTP::Server::Context) : String
          title = "Updates"
          nav = "updates"
          views = host_views
          env.set "scripts", "js/system.js"
          render "src/views/system/updates.ecr", "src/views/layout.ecr"
        end

        def self.host_for(env : HTTP::Server::Context) : Hotdish::Host?
          id = env.params.url["host_id"]?.try(&.to_i64?)
          id ? Hotdish::Hosts.get?(id) : nil
        end

        def self.upgrade(env : HTTP::Server::Context) : String?
          host = host_for(env)
          return redirect_with(env, "/system/updates", "error", "That host isn't connected right now.") unless host
          if upgrade_job_active?(host.id)
            return redirect_with(env, "/system/updates", "error", "#{host.name} is already upgrading.")
          end
          who = actor(env)
          job_id = Hotdish::Jobs.enqueue("host.upgrade", host_id: host.id, actor: who.name, params: {host: host.name}) do |reporter|
            host.apt_upgrade(reporter)
          end
          Hotdish::Audit.record("host.upgrade", who, target: host.name, details: {job_id: job_id})
          redirect_with(env, "/jobs", "success", "Upgrade of #{host.name} started as job #{job_id}.")
        end

        def self.reboot(env : HTTP::Server::Context) : String?
          host = host_for(env)
          return redirect_with(env, "/system/updates", "error", "That host isn't connected right now.") unless host
          who = actor(env)
          unless env.params.body["confirm"]? == host.name
            return redirect_with(env, "/system/updates", "error", "Type #{host.name} to confirm the reboot.")
          end
          vms = restarting_vms(host.id)
          Hotdish::Audit.record("host.reboot", who, target: host.name, details: {vms: vms})
          begin
            host.reboot_host
          rescue error : Hotdish::Host::Error
            Hotdish::Audit.record("host.reboot", who, target: host.name, details: {error: error.message.to_s}, result: Hotdish::Audit::Result::Failed)
            return redirect_with(env, "/system/updates", "error", "Couldn't reboot #{host.name}: #{error.message}")
          end
          redirect_with(env, "/system/updates", "success", "Rebooting #{host.name}. This page will be unreachable for a few minutes.")
        end
      end
    end
  end
end
