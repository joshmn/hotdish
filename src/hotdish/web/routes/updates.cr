require "kemal"
require "../helpers"
require "../auth_handler"

module Hotdish
  module Web
    module Routes
      module Updates
        extend Helpers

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

        def self.page(env : HTTP::Server::Context) : String
          local = Hotdish.db.reader.query_one?("SELECT id FROM hosts WHERE kind = 'local' ORDER BY id LIMIT 1", as: Int64) || 1_i64
          env.redirect("/hosts/#{local}?tab=updates")
          ""
        end

        def self.updates_path(host_id : Int64) : String
          "/hosts/#{host_id}?tab=updates"
        end

        def self.host_for(env : HTTP::Server::Context) : Hotdish::Host?
          id = env.params.url["host_id"]?.try(&.to_i64?)
          id ? Hotdish::Hosts.get?(id) : nil
        end

        def self.upgrade(env : HTTP::Server::Context) : String?
          host = host_for(env)
          return redirect_with(env, "/hosts", "error", "That host isn't connected right now.") unless host
          if upgrade_job_active?(host.id)
            return redirect_with(env, updates_path(host.id), "error", "#{host.name} is already upgrading.")
          end
          who = actor(env)
          job_id = Hotdish::Jobs.enqueue("host.upgrade", host_id: host.id, actor: who, params: {host: host.name}, subject: Hotdish::Jobs::Subject.host(host.id, host.name)) do |reporter|
            host.apt_upgrade(reporter)
          end
          Hotdish::Audit.record("host.upgrade", who, target: host.name, details: {job_id: job_id})
          redirect_with(env, "/jobs", "success", "Upgrading #{host.name}. Job #{job_id} has the log.")
        end

        def self.reboot(env : HTTP::Server::Context) : String?
          host = host_for(env)
          return redirect_with(env, "/hosts", "error", "That host isn't connected right now.") unless host
          who = actor(env)
          unless env.params.body["confirm"]? == host.name
            return redirect_with(env, updates_path(host.id), "error", "Type #{host.name} to confirm the reboot.")
          end
          vms = restarting_vms(host.id)
          Hotdish::Audit.record("host.reboot", who, target: host.name, details: {vms: vms})
          begin
            host.reboot_host
          rescue error : Hotdish::Host::Error
            Hotdish::Audit.record("host.reboot", who, target: host.name, details: {error: error.message.to_s}, result: Hotdish::Audit::Result::Failed)
            return redirect_with(env, updates_path(host.id), "error", "Couldn't reboot #{host.name}: #{error.message}")
          end
          redirect_with(env, updates_path(host.id), "success", "Rebooting #{host.name}. It'll be offline for a few minutes.")
        end
      end
    end
  end
end
