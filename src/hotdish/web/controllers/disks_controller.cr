require "../controller"
require "json"
require "../helpers"
require "../presenters/params"
require "../presenters/vm_presenter"
require "../presenters/api"
require "../../vms/disks"
require "./vm_resource_controller"

module Hotdish
  module Web
    module Controllers
      class DisksController < VMResourceController
        def self.routes : Nil
          post "/vms/:name/disks" do |env|
            Hotdish::Web::Controllers::DisksController.new(env).create
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/vms/:name/disks/:disk/grow" do |env|
            Hotdish::Web::Controllers::DisksController.new(env).grow
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/vms/:name/disks/:disk/format" do |env|
            Hotdish::Web::Controllers::DisksController.new(env).format_disk
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/vms/:name/disks/:disk/remove" do |env|
            Hotdish::Web::Controllers::DisksController.new(env).remove
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          get "/api/v1/vms/:name/disks" do |env|
            Hotdish::Web::Controllers::DisksController.new(env).api_index
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/vms/:name/disks" do |env|
            Hotdish::Web::Controllers::DisksController.new(env).api_create
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/vms/:name/disks/:disk/grow" do |env|
            Hotdish::Web::Controllers::DisksController.new(env).api_grow
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/vms/:name/disks/:disk/format" do |env|
            Hotdish::Web::Controllers::DisksController.new(env).api_format
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/vms/:name/disks/:disk/remove" do |env|
            Hotdish::Web::Controllers::DisksController.new(env).api_remove
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
        end

        def create : String
          with_vm do |vm|
            fields = Params.from_form(context.params.body)
            outcome = Hotdish::VMs::Disks.add(vm, Params.text(fields, "name"), Params.disk_gb(Params.text(fields, "size", "size_gb")), actor(context))
            redirect_with(context, settings(vm), "success", outcome.message)
          end
        end

        def grow : String
          with_vm do |vm|
            fields = Params.from_form(context.params.body)
            outcome = Hotdish::VMs::Disks.grow(vm, context.params.url["disk"], Params.disk_gb(Params.text(fields, "size", "size_gb")), actor(context))
            redirect_with(context, settings(vm), "success", outcome.message)
          end
        end

        def format_disk : String
          with_vm do |vm|
            outcome = Hotdish::VMs::Disks.format(vm, context.params.url["disk"], actor(context))
            redirect_with(context, settings(vm), "success", outcome.message)
          end
        end

        def remove : String
          with_vm do |vm|
            disk = context.params.url["disk"]
            Hotdish::VMs::Disks.remove(vm, disk, Params.text(Params.from_form(context.params.body), "confirm_name"), actor(context))
            redirect_with(context, settings(vm), "success", "Removed #{disk} from #{vm.name} and deleted its data.")
          end
        end

        def api_index : String
          Api.vm(context) { |vm| {disks: Hotdish::VMs::Disks.list(vm.id).map { |disk| json(disk) }}.to_json }
        end

        def api_create : String
          Api.vm(context) do |vm|
            fields = Params.from_request(context)
            outcome = Hotdish::VMs::Disks.add(vm, Params.text(fields, "name"), Params.disk_gb(Params.text(fields, "size_gb", "size")), actor(context))
            response.status_code = 201
            {disk: json(outcome.disk), message: outcome.message}.to_json
          end
        end

        def api_grow : String
          Api.vm(context) do |vm|
            fields = Params.from_request(context)
            outcome = Hotdish::VMs::Disks.grow(vm, context.params.url["disk"], Params.disk_gb(Params.text(fields, "size_gb", "size")), actor(context))
            {disk: json(outcome.disk), message: outcome.message}.to_json
          end
        end

        def api_format : String
          Api.vm(context) do |vm|
            outcome = Hotdish::VMs::Disks.format(vm, context.params.url["disk"], actor(context))
            {disk: json(outcome.disk), message: outcome.message}.to_json
          end
        end

        def api_remove : String
          Api.vm(context) do |vm|
            Hotdish::VMs::Disks.remove(vm, context.params.url["disk"], Params.text(Params.from_request(context), "confirm_name"), actor(context))
            {ok: true}.to_json
          end
        end

        def settings(vm : Hotdish::VMs::VM) : String
          VMPresenter.settings_path(vm.name, "resources", "disks")
        end

        def json(disk : Hotdish::VMs::Disks::Disk) : NamedTuple(name: String, size_gb: Int64, target: String, device: String, by_id: String, formatted: Bool, mount_point: String?, waiting_for_start: Bool, created_at: Int64)
          {
            name:              disk.name,
            size_gb:           disk.size_gb,
            target:            disk.target,
            device:            disk.device,
            by_id:             disk.by_id,
            formatted:         disk.formatted,
            mount_point:       disk.formatted ? disk.mount_point : nil,
            waiting_for_start: disk.pending_start,
            created_at:        disk.created_at,
          }
        end
      end
    end
  end
end
