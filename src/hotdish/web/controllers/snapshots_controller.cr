require "../presenters/vm_snapshot_schedule"
require "../controller"
require "json"
require "uri"
require "../helpers"
require "../params"
require "../presenters/vm_presenter"
require "../api"
require "../../snapshots"
require "./vm_resource_controller"

module Hotdish
  module Web
    module Controllers
      class SnapshotsController < VMResourceController
        Log = ::Log.for("web.snapshots")

        def self.routes : Nil
          Amber::Server.router.draw :web do
            route :post, "/vms/:name/snapshots", Hotdish::Web::Controllers::SnapshotsController, :create
            route :post, "/vms/:name/snapshots/:snapshot/revert", Hotdish::Web::Controllers::SnapshotsController, :revert
            route :post, "/vms/:name/snapshots/:snapshot/delete", Hotdish::Web::Controllers::SnapshotsController, :delete
            route :get, "/api/v1/vms/:name/snapshots", Hotdish::Web::Controllers::SnapshotsController, :api_index
            route :head, "/api/v1/vms/:name/snapshots", Hotdish::Web::Controllers::SnapshotsController, :api_index
            route :post, "/api/v1/vms/:name/snapshots", Hotdish::Web::Controllers::SnapshotsController, :api_create
            route :post, "/api/v1/vms/:name/snapshots/:snapshot/revert", Hotdish::Web::Controllers::SnapshotsController, :api_revert
            route :post, "/api/v1/vms/:name/snapshots/:snapshot/delete", Hotdish::Web::Controllers::SnapshotsController, :api_delete
            route :get, "/vms/:name/snapshot-schedule", Hotdish::Web::Controllers::SnapshotsController, :schedule
            route :head, "/vms/:name/snapshot-schedule", Hotdish::Web::Controllers::SnapshotsController, :schedule
            route :post, "/vms/:name/snapshot-schedule", Hotdish::Web::Controllers::SnapshotsController, :save_schedule
            route :post, "/vms/:name/snapshot-schedule/reset", Hotdish::Web::Controllers::SnapshotsController, :reset_schedule
            route :get, "/api/v1/vms/:name/snapshot-schedule", Hotdish::Web::Controllers::SnapshotsController, :api_schedule
            route :head, "/api/v1/vms/:name/snapshot-schedule", Hotdish::Web::Controllers::SnapshotsController, :api_schedule
            route :post, "/api/v1/vms/:name/snapshot-schedule", Hotdish::Web::Controllers::SnapshotsController, :api_save_schedule
            route :put, "/api/v1/vms/:name/snapshot-schedule", Hotdish::Web::Controllers::SnapshotsController, :api_save_schedule
            route :post, "/api/v1/vms/:name/snapshot-schedule/reset", Hotdish::Web::Controllers::SnapshotsController, :api_reset_schedule
          end
        end

        def api_index : String
          Api.vm(context) { |vm| {snapshots: Hotdish::Snapshots::Service.list(vm)}.to_json }
        end

        def api_create : String
          Api.vm(context) do |vm|
            created = Hotdish::Snapshots::Service.create(vm, Params.text(Params.from_request(context), "description"), actor(context))
            if snapshot = created.snapshot
              response.status_code = 201
              {snapshot: snapshot, job_id: created.job_id}.to_json
            else
              response.status_code = 202
              {job_id: created.job_id}.to_json
            end
          end
        end

        def api_revert : String
          Api.vm(context) do |vm|
            typed = Params.confirm_name(Params.from_request(context))
            job_id = Hotdish::Snapshots::Service.revert(vm, request.matched_route.params["snapshot"], typed, actor(context))
            response.status_code = 202
            {job_id: job_id}.to_json
          end
        end

        def api_delete : String
          Api.vm(context) do |vm|
            job_id = Hotdish::Snapshots::Service.delete(vm, request.matched_route.params["snapshot"], actor(context))
            response.status_code = 202
            {job_id: job_id}.to_json
          end
        end

        def schedule : String
          with_vm { |vm| schedule_page(vm) }
        end

        def reset_schedule : String
          with_vm do |vm|
            Hotdish::Snapshots::Policy.reset(vm, actor(context))
            redirect_with(context, tab_path(vm), "success", "#{vm.name} uses the snapshot defaults again.")
          end
        end

        def api_schedule : String
          Api.vm(context) { |vm| schedule_json(vm) }
        end

        def api_reset_schedule : String
          Api.vm(context) do |vm|
            Hotdish::Snapshots::Policy.reset(vm, actor(context))
            schedule_json(vm)
          end
        end

        def api_save_schedule : String
          Api.vm(context) do |vm|
            Hotdish::Snapshots::Policy.save(vm, Hotdish::Snapshots::Policy.parse(strings(Params.from_request(context))), actor(context))
            schedule_json(vm)
          end
        end

        def strings(fields : Params::Fields) : Hash(String, String)
          fields.each_with_object({} of String => String) do |(key, value), hash|
            hash[key] = value if value.is_a?(String)
          end
        end

        def schedule_json(vm : Hotdish::VMs::VM) : String
          plan = Presenters::SnapshotsPresenter.schedule_view(vm.id)
          {
            schedule:  plan.schedule,
            custom:    plan.custom?,
            overrides: plan.override,
            defaults:  plan.defaults,
            next_at:   plan.next_at,
            last_run:  plan.last_run,
          }.to_json
        end

        def schedule_page(vm : Hotdish::VMs::VM, errors : Array(String) = [] of String, submitted : Hash(String, String)? = nil) : String
          title = "#{vm.name} snapshot schedule"
          nav = "vms"
          plan = Presenters::SnapshotsPresenter.schedule_view(vm.id)
          schedule_form = Presenters::VMSnapshotSchedule.new(plan, submitted)
          application_layout = Presenters::ApplicationLayout.load(context)
          render "vms/snapshot_schedule.ecr"
        end

        def save_schedule : String
          with_vm do |vm|
            fields = strings(Params.from_form(RequestData.form(context)))
            begin
              Hotdish::Snapshots::Policy.save(vm, Hotdish::Snapshots::Policy.parse(fields), actor(context))
              redirect_with(context, tab_path(vm), "success", "Saved the snapshot schedule for #{vm.name}.")
            rescue error : Hotdish::Snapshots::ValidationError
              response.status_code = 422
              kept = fields.select { |key, value| Hotdish::Snapshots::Override::FIELDS.includes?(key) && !value.strip.empty? }
              schedule_page(vm, [error.message.to_s], kept)
            end
          end
        end

        def tab_path(vm : Hotdish::VMs::VM) : String
          Presenters::VMPresenter.path(vm.name, "/protect")
        end

        def create : String
          with_vm do |vm|
            created = Hotdish::Snapshots::Service.create(vm, Params.text(Params.from_form(RequestData.form(context)), "description"), actor(context))
            if created.snapshot
              redirect_with(context, tab_path(vm), "success", "Took a snapshot of #{vm.name}.")
            else
              redirect_with(context, tab_path(vm), "success", "Taking a snapshot of #{vm.name}. It's still running.")
            end
          end
        end

        def revert : String
          with_vm do |vm|
            typed = Params.confirm_name(Params.from_form(RequestData.form(context)))
            Hotdish::Snapshots::Service.revert(vm, request.matched_route.params["snapshot"], typed, actor(context))
            redirect_with(context, tab_path(vm), "success", "Rolling #{vm.name} back to #{request.matched_route.params["snapshot"]}.")
          end
        end

        def delete : String
          with_vm do |vm|
            Hotdish::Snapshots::Service.delete(vm, request.matched_route.params["snapshot"], actor(context))
            redirect_with(context, tab_path(vm), "success", "Deleting snapshot #{request.matched_route.params["snapshot"]} from #{vm.name}.")
          end
        end
      end
    end
  end
end
