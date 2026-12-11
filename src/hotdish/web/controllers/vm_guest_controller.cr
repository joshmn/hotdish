require "./vm_resource_controller"
require "../../vms/service/guest"
require "../../vms/service/run_scripts"
require "../../vms/service/integrations"

module Hotdish
  module Web
    module Controllers
      class VMGuestController < VMResourceController
        def self.routes : Nil
          Amber::Server.router.draw :web do
            route :post, "/vms/:name/run", Hotdish::Web::Controllers::VMGuestController, :run
            route :post, "/vms/:name/run-scripts", Hotdish::Web::Controllers::VMGuestController, :run_scripts
            route :post, "/vms/:name/integrations/:integration/install", Hotdish::Web::Controllers::VMGuestController, :install_integration
            route :post, "/vms/:name/integrations/:integration/remove", Hotdish::Web::Controllers::VMGuestController, :remove_integration
            route :post, "/api/v1/vms/:name/exec", Hotdish::Web::Controllers::VMGuestController, :api_exec
            route :get, "/api/v1/vms/:name/integrations", Hotdish::Web::Controllers::VMGuestController, :api_integrations
            route :head, "/api/v1/vms/:name/integrations", Hotdish::Web::Controllers::VMGuestController, :api_integrations
            route :post, "/api/v1/vms/:name/integrations/:integration/install", Hotdish::Web::Controllers::VMGuestController, :api_install_integration
            route :post, "/api/v1/vms/:name/integrations/:integration/remove", Hotdish::Web::Controllers::VMGuestController, :api_remove_integration
            route :post, "/api/v1/vms/:name/run-scripts", Hotdish::Web::Controllers::VMGuestController, :api_run_scripts
          end
        end

        def install_integration : String
          integration(install: true)
        end

        def remove_integration : String
          integration(install: false)
        end

        def api_exec : String
          Api.vm(context) do |vm|
            command = Params.command(Params.from_request(context))
            result = Hotdish::VMs::Service.run_command(vm, command, actor(context))
            {exit_code: result.exit_code, stdout: result.stdout, stderr: result.stderr, timed_out: result.timed_out}.to_json
          end
        end

        def api_integrations : String
          Api.vm(context) do |vm|
            {integrations: Hotdish::GuestIntegrations.rows(vm).map { |row| Presenters::VMPresenter.integration_json(row) }}.to_json
          end
        end

        def api_install_integration : String
          Api.vm(context) do |vm|
            job_id = Hotdish::VMs::Service.install_integration(vm, request.matched_route.params["integration"], actor(context))
            response.status_code = 202
            {job_id: job_id}.to_json
          end
        end

        def api_remove_integration : String
          Api.vm(context) do |vm|
            job_id = Hotdish::VMs::Service.remove_integration(vm, request.matched_route.params["integration"], actor(context))
            response.status_code = 202
            {job_id: job_id}.to_json
          end
        end

        def api_run_scripts : String
          Api.vm(context) do |vm|
            job_id = Hotdish::VMs::Service.run_scripts(vm, Params.script_ids(Params.from_request(context)), actor(context))
            response.status_code = 202
            {job_id: job_id}.to_json
          end
        end

        def run : String
          with_vm do |vm|
            command = Params.command(Params.from_form(RequestData.form(context)))
            result = Hotdish::VMs::Service.run_command(vm, command, actor(context))
            redirect_with(context, Presenters::VMPresenter.settings_path(vm.name, "setup", "run-command"), result.success? ? "success" : "warning", Presenters::VMPresenter.run_summary(result))
          end
        end

        def run_scripts : String
          with_vm do |vm|
            job_id = Hotdish::VMs::Service.run_scripts(vm, Params.script_ids(Params.from_form(RequestData.form(context))), actor(context))
            redirect_with(context, "/jobs/#{job_id}", "success", "Running scripts on #{vm.name}.")
          end
        end

        def integration(install : Bool) : String
          with_vm do |vm|
            id = request.matched_route.params["integration"]
            title = Hotdish::GuestIntegrations.find!(id).title
            if install
              job_id = Hotdish::VMs::Service.install_integration(vm, id, actor(context))
              redirect_with(context, "/jobs/#{job_id}", "success", "Installing #{title} on #{vm.name}.")
            else
              job_id = Hotdish::VMs::Service.remove_integration(vm, id, actor(context))
              redirect_with(context, "/jobs/#{job_id}", "success", "Removing #{title} from #{vm.name}.")
            end
          end
        end
      end
    end
  end
end
