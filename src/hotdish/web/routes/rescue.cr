require "kemal"
require "json"
require "../helpers"
require "../presenters/params"
require "../presenters/vm_presenter"
require "../presenters/api"
require "../../vms/rescue"
require "./vms"

module Hotdish
  module Web
    module Routes
      module Rescue
        extend Helpers

        def self.draw : Nil
          post "/vms/:name/rescue" do |env|
            VMs.with_vm(env) do |vm|
              stop = Params.bool(Params.text(Params.from_form(env.params.body), "stop"), false)
              Hotdish::VMs::Rescue.enter(vm, stop, actor(env))
              redirect_with(env, overview(vm), "success", "Booting #{vm.name} into rescue mode. The steps show up here once it's ready.")
            end
          end

          post "/vms/:name/rescue/boot" do |env|
            VMs.with_vm(env) do |vm|
              Hotdish::VMs::Rescue.boot(vm, actor(env))
              redirect_with(env, overview(vm), "success", "Booting the rescue system on #{vm.name} again.")
            end
          end

          post "/vms/:name/rescue/leave" do |env|
            VMs.with_vm(env) do |vm|
              Hotdish::VMs::Rescue.leave(vm, actor(env))
              redirect_with(env, overview(vm), "success", "Leaving rescue mode. #{vm.name} will start from its own disk again.")
            end
          end

          get "/api/v1/vms/:name/rescue" do |env|
            Api.vm(env) { |vm| {rescue: json(vm)}.to_json }
          end

          post "/api/v1/vms/:name/rescue" do |env|
            Api.vm(env) do |vm|
              stop = Params.bool(Params.text(Params.from_request(env), "stop"), false)
              job_id = Hotdish::VMs::Rescue.enter(vm, stop, actor(env))
              env.response.status_code = 202
              {job_id: job_id}.to_json
            end
          end

          post "/api/v1/vms/:name/rescue/boot" do |env|
            Api.vm(env) do |vm|
              job_id = Hotdish::VMs::Rescue.boot(vm, actor(env))
              env.response.status_code = 202
              {job_id: job_id}.to_json
            end
          end

          post "/api/v1/vms/:name/rescue/leave" do |env|
            Api.vm(env) do |vm|
              job_id = Hotdish::VMs::Rescue.leave(vm, actor(env))
              env.response.status_code = 202
              {job_id: job_id}.to_json
            end
          end
        end

        def self.overview(vm : Hotdish::VMs::VM) : String
          VMPresenter.path(vm.name, "?tab=protect#rescue")
        end

        def self.json(vm : Hotdish::VMs::VM) : NamedTuple(active: Bool, phase: String?, error: String?, started_at: Int64?, started_by: String?, username: String, password: String?, disk: String, partition: String?, filesystem: String?, mount: String?)
          current = Hotdish::VMs::Repo.find?(vm.id) || vm
          session = current.rescue? ? Hotdish::VMs::Rescue.find?(current.id) : nil
          steps = Hotdish::VMs::RescueSteps.for(current)
          {
            active:     current.rescue?,
            phase:      session.try(&.phase),
            error:      session.try(&.error),
            started_at: session.try(&.started_at),
            started_by: session.try(&.started_by),
            username:   Hotdish::VMs::RescueSteps.login(current),
            password:   session ? Hotdish::VMs::Rescue.password(current.id) : nil,
            disk:       Hotdish::VMs::Rescue::DISK_DEVICE,
            partition:  steps.root,
            filesystem: steps.filesystem,
            mount:      steps.mount,
          }
        end
      end
    end
  end
end
