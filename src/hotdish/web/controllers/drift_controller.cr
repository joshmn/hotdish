require "../controller"
require "json"
require "../helpers"
require "../presenters/params"
require "../presenters/vm_presenter"
require "../presenters/drift_presenter"
require "../presenters/api"
require "../../vms/drift"

module Hotdish
  module Web
    module Controllers
      class DriftController < Controller
        Log = ::Log.for("web.drift")

        def self.routes : Nil
          get "/system/drift" do |env|
            Hotdish::Web::Controllers::DriftController.new(env).page
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/system/drift/adopt" do |env|
            Hotdish::Web::Controllers::DriftController.new(env).adopt
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/system/drift/refresh" do |env|
            Hotdish::Web::Controllers::DriftController.new(env).refresh
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          get "/api/v1/drift" do |env|
            Hotdish::Web::Controllers::DriftController.new(env).api_index
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/drift/adopt" do |env|
            Hotdish::Web::Controllers::DriftController.new(env).api_adopt
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/drift/refresh" do |env|
            Hotdish::Web::Controllers::DriftController.new(env).api_refresh
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
        end

        def api_index : String
          Api.call(context) { {hosts: DriftPresenter.reports.map { |entry| DriftPresenter.json(entry) }}.to_json }
        end

        def api_adopt : String
          Api.call(context) do
            vm = adopt_vm(Params.from_request(context), actor(context))
            response.status_code = 201
            {vm: {id: vm.id, name: vm.name}}.to_json
          end
        end

        def api_refresh : String
          Api.call(context) { {job_id: refresh_host(Params.from_request(context), actor(context))}.to_json }
        end

        def adopt_vm(fields : Params::Fields, actor : Hotdish::Audit::Actor) : Hotdish::VMs::VM
          name = Params.text(fields, "name") || ""
          raise Hotdish::VMs::ValidationError.new("choose a domain to adopt") if name.empty?
          unless name.matches?(Hotdish::VMs::Service::NAME_PATTERN)
            raise Hotdish::VMs::ValidationError.new("#{name} isn't a valid VM name. Rename the domain in libvirt, then adopt it")
          end
          Hotdish::VMs::Drift.adopt(name, Params.existing_host_id(fields), actor)
        end

        def refresh_host(fields : Params::Fields, actor : Hotdish::Audit::Actor) : Int64
          Hotdish::VMs::Drift.refresh(Params.existing_host_id(fields), actor)
        end

        def page : String
          title = "Drift"
          nav = "drift"
          drifts = DriftPresenter.reports
          env = context
          render "src/views/drift/index.ecr", "src/views/layout.ecr"
        end

        def adopt : String
          vm = adopt_vm(Params.from_form(context.params.body), actor(context))
          redirect_with(context, VMPresenter.path(vm.name), "success", "Adopted #{vm.name}. It's in your VM list now.")
        rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
          Log.warn { "couldn't adopt a domain: #{error.message}" }
          redirect_with(context, "/system/drift", "error", VMPresenter.sentence(error.message))
        end

        def refresh : String
          job_id = refresh_host(Params.from_form(context.params.body), actor(context))
          redirect_with(context, "/jobs/#{job_id}", "success", "Checking the host for drift.")
        rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
          Log.warn { "couldn't start a drift check: #{error.message}" }
          redirect_with(context, "/system/drift", "error", VMPresenter.sentence(error.message))
        end
      end
    end
  end
end
