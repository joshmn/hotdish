require "./vm_resource_controller"
require "../../vms/service/reinstall"
require "../presenters/delete_preview"

module Hotdish
  module Web
    module Controllers
      class VMManagementController < VMResourceController
        def self.routes : Nil
          Amber::Server.router.draw :web do
            route :post, "/vms/:name/protect", Hotdish::Web::Controllers::VMManagementController, :protect
            route :post, "/vms/:name/notes", Hotdish::Web::Controllers::VMManagementController, :notes
            route :post, "/vms/:name/delete", Hotdish::Web::Controllers::VMManagementController, :delete
            route :post, "/vms/:name/cleanup", Hotdish::Web::Controllers::VMManagementController, :cleanup
            route :post, "/vms/:name/reinstall", Hotdish::Web::Controllers::VMManagementController, :reinstall
            route :get, "/api/v1/vms/:name/delete-preview", Hotdish::Web::Controllers::VMManagementController, :api_delete_preview
            route :head, "/api/v1/vms/:name/delete-preview", Hotdish::Web::Controllers::VMManagementController, :api_delete_preview
            route :post, "/api/v1/vms/:name/delete", Hotdish::Web::Controllers::VMManagementController, :api_delete
            route :post, "/api/v1/vms/:name/cleanup", Hotdish::Web::Controllers::VMManagementController, :api_cleanup
            route :post, "/api/v1/vms/:name/reinstall", Hotdish::Web::Controllers::VMManagementController, :api_reinstall
            route :post, "/api/v1/vms/:name/protect", Hotdish::Web::Controllers::VMManagementController, :api_protect
            route :post, "/api/v1/vms/:name/notes", Hotdish::Web::Controllers::VMManagementController, :api_notes
          end
        end

        def api_delete_preview : String
          Api.vm(context) do |vm|
            host_name = Hotdish::Hosts.get?(vm.host_id).try(&.name) || "its host"
            Hotdish::Web::Presenters::DeletePreview.build(vm, host_name).to_json
          end
        end

        def api_delete : String
          Api.vm(context) do |vm|
            job_id = Hotdish::VMs::Service.delete(vm, Params.confirm_name(Params.from_request(context)), actor(context))
            {job_id: job_id}.to_json
          end
        end

        def api_cleanup : String
          Api.vm(context) do |vm|
            job_id = Hotdish::VMs::Service.cleanup(vm, Params.confirm_name(Params.from_request(context)), actor(context))
            {job_id: job_id}.to_json
          end
        end

        def api_reinstall : String
          Api.vm(context) do |vm|
            fields = Params.from_request(context)
            job_id = Hotdish::VMs::Service.reinstall(vm, Params.reinstall(fields), Params.confirm_name(fields), actor(context))
            response.status_code = 202
            {job_id: job_id}.to_json
          end
        end

        def api_protect : String
          Api.vm(context) do |vm|
            fields = Params.from_request(context)
            on = Params.bool(Params.text(fields, "protected"), true)
            Hotdish::VMs::Service.set_protected(vm, on, Params.text(fields, "confirm_name", "typed_name"), actor(context))
            {ok: true, vm: Presenters::VMPresenter.current_json(vm)}.to_json
          end
        end

        def api_notes : String
          Api.vm(context) do |vm|
            value = Params.from_request(context)["notes"]?
            Hotdish::VMs::Service.update_notes(vm, value.is_a?(String) ? value : "", actor(context))
            {ok: true, vm: Presenters::VMPresenter.current_json(vm)}.to_json
          end
        end

        def protect : String
          with_vm do |vm|
            fields = Params.from_form(RequestData.form(context))
            on = Params.bool(Params.text(fields, "protected"), true)
            Hotdish::VMs::Service.set_protected(vm, on, Params.text(fields, "confirm_name"), actor(context))
            redirect_with(context, back_path(vm), "success", on ? "#{vm.name} is protected. Stop, force off, reinstall, delete, restore in place and snapshot roll-back are blocked until you turn protection off." : "Protection is off on #{vm.name}. Everything protection blocked works on it again.")
          end
        end

        def notes : String
          with_vm do |vm|
            Hotdish::VMs::Service.update_notes(vm, RequestData.form(context)["notes"]? || "", actor(context))
            redirect_with(context, back_path(vm), "success", "Saved the notes for #{vm.name}.")
          end
        end

        def delete : String
          with_vm do |vm|
            job_id = Hotdish::VMs::Service.delete(vm, Params.confirm_name(Params.from_form(RequestData.form(context))), actor(context))
            redirect_with(context, "/jobs/#{job_id}", "success", "Deleting #{vm.name}.")
          end
        end

        def reinstall : String
          with_vm do |vm|
            fields = Params.from_form(RequestData.form(context))
            Hotdish::VMs::Service.reinstall(vm, Params.reinstall(fields), Params.confirm_name(fields), actor(context))
            redirect_with(context, Presenters::VMPresenter.path(vm.name), "success", "Reinstalling #{vm.name}.")
          end
        end

        def cleanup : String
          with_vm do |vm|
            job_id = Hotdish::VMs::Service.cleanup(vm, Params.confirm_name(Params.from_form(RequestData.form(context))), actor(context))
            redirect_with(context, "/jobs/#{job_id}", "success", "Cleaning up #{vm.name}.")
          end
        end
      end
    end
  end
end
