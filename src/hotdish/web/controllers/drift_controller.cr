require "../controller"
require "json"
require "../helpers"
require "../params"
require "../presenters/vm_presenter"
require "../presenters/drift_presenter"
require "../api"
require "../../vms/drift"

module Hotdish
  module Web
    module Controllers
      class DriftController < Controller
        Log = ::Log.for("web.drift")

        def self.routes : Nil
          Amber::Server.router.draw :web do
            route :get, "/system/drift", Hotdish::Web::Controllers::DriftController, :page
            route :head, "/system/drift", Hotdish::Web::Controllers::DriftController, :page
            route :post, "/system/drift/adopt", Hotdish::Web::Controllers::DriftController, :adopt
            route :post, "/system/drift/refresh", Hotdish::Web::Controllers::DriftController, :refresh
            route :get, "/api/v1/drift", Hotdish::Web::Controllers::DriftController, :api_index
            route :head, "/api/v1/drift", Hotdish::Web::Controllers::DriftController, :api_index
            route :post, "/api/v1/drift/adopt", Hotdish::Web::Controllers::DriftController, :api_adopt
            route :post, "/api/v1/drift/refresh", Hotdish::Web::Controllers::DriftController, :api_refresh
          end
        end

        def api_index : String
          Api.call(context) { {hosts: Presenters::DriftPresenter.reports.map { |entry| Presenters::DriftPresenter.json(entry) }}.to_json }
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
          drifts = Presenters::DriftPresenter.reports
          application_layout = Presenters::ApplicationLayout.load(context)
          render "drift/index.ecr"
        end

        def adopt : String
          vm = adopt_vm(Params.from_form(RequestData.form(context)), actor(context))
          redirect_with(context, Presenters::VMPresenter.path(vm.name), "success", "Adopted #{vm.name}. It's in your VM list now.")
        rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
          Log.warn { "couldn't adopt a domain: #{error.message}" }
          redirect_with(context, "/system/drift", "error", Presenters::VMPresenter.sentence(error.message))
        end

        def refresh : String
          job_id = refresh_host(Params.from_form(RequestData.form(context)), actor(context))
          redirect_with(context, "/jobs/#{job_id}", "success", "Checking the host for drift.")
        rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
          Log.warn { "couldn't start a drift check: #{error.message}" }
          redirect_with(context, "/system/drift", "error", Presenters::VMPresenter.sentence(error.message))
        end
      end
    end
  end
end
