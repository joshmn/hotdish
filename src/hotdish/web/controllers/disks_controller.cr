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
          Amber::Server.router.draw :web do
            route :post, "/vms/:name/disks", Hotdish::Web::Controllers::DisksController, :create
            route :post, "/vms/:name/disks/:disk/grow", Hotdish::Web::Controllers::DisksController, :grow
            route :post, "/vms/:name/disks/:disk/format", Hotdish::Web::Controllers::DisksController, :format_disk
            route :post, "/vms/:name/disks/:disk/remove", Hotdish::Web::Controllers::DisksController, :remove
            route :get, "/api/v1/vms/:name/disks", Hotdish::Web::Controllers::DisksController, :api_index
            route :head, "/api/v1/vms/:name/disks", Hotdish::Web::Controllers::DisksController, :api_index
            route :post, "/api/v1/vms/:name/disks", Hotdish::Web::Controllers::DisksController, :api_create
            route :post, "/api/v1/vms/:name/disks/:disk/grow", Hotdish::Web::Controllers::DisksController, :api_grow
            route :post, "/api/v1/vms/:name/disks/:disk/format", Hotdish::Web::Controllers::DisksController, :api_format
            route :post, "/api/v1/vms/:name/disks/:disk/remove", Hotdish::Web::Controllers::DisksController, :api_remove
          end
        end

        def create : String
          with_vm do |vm|
            fields = Params.from_form(RequestData.form(context))
            outcome = Hotdish::VMs::Disks.add(vm, Params.text(fields, "name"), Params.disk_gb(Params.text(fields, "size", "size_gb")), actor(context))
            redirect_with(context, settings(vm), "success", outcome.message)
          end
        end

        def grow : String
          with_vm do |vm|
            fields = Params.from_form(RequestData.form(context))
            outcome = Hotdish::VMs::Disks.grow(vm, request.matched_route.params["disk"], Params.disk_gb(Params.text(fields, "size", "size_gb")), actor(context))
            redirect_with(context, settings(vm), "success", outcome.message)
          end
        end

        def format_disk : String
          with_vm do |vm|
            outcome = Hotdish::VMs::Disks.format(vm, request.matched_route.params["disk"], actor(context))
            redirect_with(context, settings(vm), "success", outcome.message)
          end
        end

        def remove : String
          with_vm do |vm|
            disk = request.matched_route.params["disk"]
            Hotdish::VMs::Disks.remove(vm, disk, Params.text(Params.from_form(RequestData.form(context)), "confirm_name"), actor(context))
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
            outcome = Hotdish::VMs::Disks.grow(vm, request.matched_route.params["disk"], Params.disk_gb(Params.text(fields, "size_gb", "size")), actor(context))
            {disk: json(outcome.disk), message: outcome.message}.to_json
          end
        end

        def api_format : String
          Api.vm(context) do |vm|
            outcome = Hotdish::VMs::Disks.format(vm, request.matched_route.params["disk"], actor(context))
            {disk: json(outcome.disk), message: outcome.message}.to_json
          end
        end

        def api_remove : String
          Api.vm(context) do |vm|
            Hotdish::VMs::Disks.remove(vm, request.matched_route.params["disk"], Params.text(Params.from_request(context), "confirm_name"), actor(context))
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
