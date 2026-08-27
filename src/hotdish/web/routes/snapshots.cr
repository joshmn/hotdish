require "kemal"
require "json"
require "uri"
require "../helpers"
require "../presenters/params"
require "../presenters/vm_presenter"
require "../presenters/api"
require "../../snapshots"
require "./vms"

module Hotdish
  module Web
    module Routes
      module Snapshots
        extend Helpers

        Log = ::Log.for("web.snapshots")

        def self.draw : Nil
          post "/vms/:name/snapshots" do |env|
            create(env)
          end

          post "/vms/:name/snapshots/:snapshot/revert" do |env|
            revert(env)
          end

          post "/vms/:name/snapshots/:snapshot/delete" do |env|
            delete(env)
          end

          get "/api/v1/vms/:name/snapshots" do |env|
            Api.vm(env) { |vm| {snapshots: Hotdish::Snapshots::Service.list(vm)}.to_json }
          end

          post "/api/v1/vms/:name/snapshots" do |env|
            Api.vm(env) do |vm|
              created = Hotdish::Snapshots::Service.create(vm, Params.text(Params.from_request(env), "description"), actor(env))
              if snapshot = created.snapshot
                env.response.status_code = 201
                {snapshot: snapshot, job_id: created.job_id}.to_json
              else
                env.response.status_code = 202
                {job_id: created.job_id}.to_json
              end
            end
          end

          post "/api/v1/vms/:name/snapshots/:snapshot/revert" do |env|
            Api.vm(env) do |vm|
              typed = Params.confirm_name(Params.from_request(env))
              job_id = Hotdish::Snapshots::Service.revert(vm, env.params.url["snapshot"], typed, actor(env))
              env.response.status_code = 202
              {job_id: job_id}.to_json
            end
          end

          post "/api/v1/vms/:name/snapshots/:snapshot/delete" do |env|
            Api.vm(env) do |vm|
              job_id = Hotdish::Snapshots::Service.delete(vm, env.params.url["snapshot"], actor(env))
              env.response.status_code = 202
              {job_id: job_id}.to_json
            end
          end

          get "/vms/:name/snapshot-schedule" do |env|
            VMs.with_vm(env) { |vm| schedule_page(env, vm) }
          end

          post "/vms/:name/snapshot-schedule" do |env|
            save_schedule(env)
          end

          post "/vms/:name/snapshot-schedule/reset" do |env|
            VMs.with_vm(env) do |vm|
              Hotdish::Snapshots::Policy.reset(vm, actor(env))
              redirect_with(env, tab_path(vm), "success", "#{vm.name} uses the snapshot defaults again.")
            end
          end

          get "/api/v1/vms/:name/snapshot-schedule" do |env|
            Api.vm(env) { |vm| schedule_json(vm) }
          end

          post "/api/v1/vms/:name/snapshot-schedule" do |env|
            save_schedule_api(env)
          end

          put "/api/v1/vms/:name/snapshot-schedule" do |env|
            save_schedule_api(env)
          end

          post "/api/v1/vms/:name/snapshot-schedule/reset" do |env|
            Api.vm(env) do |vm|
              Hotdish::Snapshots::Policy.reset(vm, actor(env))
              schedule_json(vm)
            end
          end
        end

        def self.save_schedule_api(env : HTTP::Server::Context) : String
          Api.vm(env) do |vm|
            Hotdish::Snapshots::Policy.save(vm, Hotdish::Snapshots::Policy.parse(strings(Params.from_request(env))), actor(env))
            schedule_json(vm)
          end
        end

        def self.strings(fields : Params::Fields) : Hash(String, String)
          fields.each_with_object({} of String => String) do |(key, value), hash|
            hash[key] = value if value.is_a?(String)
          end
        end

        def self.schedule_json(vm : Hotdish::VMs::VM) : String
          plan = SnapshotsPresenter.schedule_view(vm.id)
          {
            schedule:  plan.schedule,
            custom:    plan.custom?,
            overrides: plan.override,
            defaults:  plan.defaults,
            next_at:   plan.next_at,
            last_run:  plan.last_run,
          }.to_json
        end

        def self.schedule_page(env : HTTP::Server::Context, vm : Hotdish::VMs::VM, errors : Array(String) = [] of String, submitted : Hash(String, String)? = nil) : String
          title = "#{vm.name} snapshot schedule"
          nav = "vms"
          plan = SnapshotsPresenter.schedule_view(vm.id)
          render "src/views/vms/snapshot_schedule.ecr", "src/views/layout.ecr"
        end

        def self.save_schedule(env : HTTP::Server::Context) : String
          VMs.with_vm(env) do |vm|
            fields = strings(Params.from_form(env.params.body))
            begin
              Hotdish::Snapshots::Policy.save(vm, Hotdish::Snapshots::Policy.parse(fields), actor(env))
              redirect_with(env, tab_path(vm), "success", "Saved the snapshot schedule for #{vm.name}.")
            rescue error : Hotdish::Snapshots::ValidationError
              env.response.status_code = 422
              kept = fields.select { |key, value| Hotdish::Snapshots::Override::FIELDS.includes?(key) && !value.strip.empty? }
              schedule_page(env, vm, [error.message.to_s], kept)
            end
          end
        end

        def self.tab_path(vm : Hotdish::VMs::VM) : String
          VMPresenter.path(vm.name, "?tab=snapshots")
        end

        def self.create(env : HTTP::Server::Context) : String
          VMs.with_vm(env) do |vm|
            created = Hotdish::Snapshots::Service.create(vm, Params.text(Params.from_form(env.params.body), "description"), actor(env))
            if created.snapshot
              redirect_with(env, tab_path(vm), "success", "Took a snapshot of #{vm.name}.")
            else
              redirect_with(env, tab_path(vm), "success", "Taking a snapshot of #{vm.name}. It's still running.")
            end
          end
        end

        def self.revert(env : HTTP::Server::Context) : String
          VMs.with_vm(env) do |vm|
            typed = Params.confirm_name(Params.from_form(env.params.body))
            Hotdish::Snapshots::Service.revert(vm, env.params.url["snapshot"], typed, actor(env))
            redirect_with(env, tab_path(vm), "success", "Rolling #{vm.name} back to #{env.params.url["snapshot"]}.")
          end
        end

        def self.delete(env : HTTP::Server::Context) : String
          VMs.with_vm(env) do |vm|
            Hotdish::Snapshots::Service.delete(vm, env.params.url["snapshot"], actor(env))
            redirect_with(env, tab_path(vm), "success", "Deleting snapshot #{env.params.url["snapshot"]} from #{vm.name}.")
          end
        end
      end
    end
  end
end
