require "../controller"
require "json"
require "../helpers"
require "../presenters/params"
require "../presenters/vm_presenter"
require "../presenters/api"
require "../../vms/rescue"
require "./vm_resource_controller"

module Hotdish
  module Web
    module Controllers
      class RescueController < VMResourceController
        def self.routes : Nil
          post "/vms/:name/rescue" do |env|
            Hotdish::Web::Controllers::RescueController.new(env).create
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/vms/:name/rescue/boot" do |env|
            Hotdish::Web::Controllers::RescueController.new(env).boot
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/vms/:name/rescue/leave" do |env|
            Hotdish::Web::Controllers::RescueController.new(env).leave
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          get "/api/v1/vms/:name/rescue" do |env|
            Hotdish::Web::Controllers::RescueController.new(env).api_show
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/vms/:name/rescue" do |env|
            Hotdish::Web::Controllers::RescueController.new(env).api_create
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/vms/:name/rescue/boot" do |env|
            Hotdish::Web::Controllers::RescueController.new(env).api_boot
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/vms/:name/rescue/leave" do |env|
            Hotdish::Web::Controllers::RescueController.new(env).api_leave
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
        end

        def create : String
          with_vm do |vm|
            stop = Params.bool(Params.text(Params.from_form(context.params.body), "stop"), false)
            Hotdish::VMs::Rescue.enter(vm, stop, actor(context))
            redirect_with(context, overview(vm), "success", "Booting #{vm.name} into rescue mode. The steps show up here once it's ready.")
          end
        end

        def boot : String
          with_vm do |vm|
            Hotdish::VMs::Rescue.boot(vm, actor(context))
            redirect_with(context, overview(vm), "success", "Booting the rescue system on #{vm.name} again.")
          end
        end

        def leave : String
          with_vm do |vm|
            Hotdish::VMs::Rescue.leave(vm, actor(context))
            redirect_with(context, overview(vm), "success", "Leaving rescue mode. #{vm.name} will start from its own disk again.")
          end
        end

        def api_show : String
          Api.vm(context) { |vm| {rescue: json(vm)}.to_json }
        end

        def api_create : String
          Api.vm(context) do |vm|
            stop = Params.bool(Params.text(Params.from_request(context), "stop"), false)
            job_id = Hotdish::VMs::Rescue.enter(vm, stop, actor(context))
            response.status_code = 202
            {job_id: job_id}.to_json
          end
        end

        def api_boot : String
          Api.vm(context) do |vm|
            job_id = Hotdish::VMs::Rescue.boot(vm, actor(context))
            response.status_code = 202
            {job_id: job_id}.to_json
          end
        end

        def api_leave : String
          Api.vm(context) do |vm|
            job_id = Hotdish::VMs::Rescue.leave(vm, actor(context))
            response.status_code = 202
            {job_id: job_id}.to_json
          end
        end

        def overview(vm : Hotdish::VMs::VM) : String
          VMPresenter.path(vm.name, "/protect#rescue")
        end

        def json(vm : Hotdish::VMs::VM) : NamedTuple(active: Bool, phase: String?, error: String?, started_at: Int64?, started_by: String?, username: String, password: String?, disk: String, partition: String?, filesystem: String?, mount: String?)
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
