require "kemal"
require "json"
require "../helpers"
require "../presenters/params"
require "../presenters/vm_presenter"
require "../presenters/drift_presenter"
require "../presenters/api"
require "../../vms/drift"

module Hotdish
  module Web
    module Routes
      module Drift
        extend Helpers

        Log = ::Log.for("web.drift")

        def self.draw : Nil
          get "/system/drift" do |env|
            page(env)
          end

          post "/system/drift/adopt" do |env|
            adopt(env)
          end

          post "/system/drift/refresh" do |env|
            refresh(env)
          end

          get "/api/v1/drift" do |env|
            Api.call(env) { {hosts: DriftPresenter.reports.map { |entry| DriftPresenter.json(entry) }}.to_json }
          end

          post "/api/v1/drift/adopt" do |env|
            Api.call(env) do
              vm = adopt_vm(Params.from_request(env), actor(env))
              env.response.status_code = 201
              {vm: {id: vm.id, name: vm.name}}.to_json
            end
          end

          post "/api/v1/drift/refresh" do |env|
            Api.call(env) { {job_id: refresh_host(Params.from_request(env), actor(env))}.to_json }
          end
        end

        def self.adopt_vm(fields : Params::Fields, actor : Hotdish::Audit::Actor) : Hotdish::VMs::VM
          name = Params.text(fields, "name") || ""
          raise Hotdish::VMs::ValidationError.new("choose a domain to adopt") if name.empty?
          unless name.matches?(Hotdish::VMs::Service::NAME_PATTERN)
            raise Hotdish::VMs::ValidationError.new("#{name} isn't a valid VM name. Rename the domain in libvirt, then adopt it")
          end
          Hotdish::VMs::Drift.adopt(name, Params.existing_host_id(fields), actor)
        end

        def self.refresh_host(fields : Params::Fields, actor : Hotdish::Audit::Actor) : Int64
          Hotdish::VMs::Drift.refresh(Params.existing_host_id(fields), actor)
        end

        def self.page(env : HTTP::Server::Context) : String
          title = "Drift"
          nav = "drift"
          drifts = DriftPresenter.reports
          render "src/views/drift/index.ecr", "src/views/layout.ecr"
        end

        def self.adopt(env : HTTP::Server::Context) : String
          vm = adopt_vm(Params.from_form(env.params.body), actor(env))
          redirect_with(env, VMPresenter.path(vm.name), "success", "Adopted #{vm.name}. It's in your VM list now.")
        rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
          Log.warn { "couldn't adopt a domain: #{error.message}" }
          redirect_with(env, "/system/drift", "error", VMPresenter.sentence(error.message))
        end

        def self.refresh(env : HTTP::Server::Context) : String
          job_id = refresh_host(Params.from_form(env.params.body), actor(env))
          redirect_with(env, "/jobs/#{job_id}", "success", "Checking the host for drift.")
        rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
          Log.warn { "couldn't start a drift check: #{error.message}" }
          redirect_with(env, "/system/drift", "error", VMPresenter.sentence(error.message))
        end
      end
    end
  end
end
