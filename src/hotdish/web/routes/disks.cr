require "kemal"
require "json"
require "../helpers"
require "../presenters/params"
require "../presenters/vm_presenter"
require "../presenters/api"
require "../../vms/disks"
require "./vms"

module Hotdish
  module Web
    module Routes
      module Disks
        extend Helpers

        def self.draw : Nil
          post "/vms/:name/disks" do |env|
            VMs.with_vm(env) do |vm|
              fields = Params.from_form(env.params.body)
              outcome = Hotdish::VMs::Disks.add(vm, Params.text(fields, "name"), Params.disk_gb(Params.text(fields, "size", "size_gb")), actor(env))
              redirect_with(env, settings(vm), "success", outcome.message)
            end
          end

          post "/vms/:name/disks/:disk/grow" do |env|
            VMs.with_vm(env) do |vm|
              fields = Params.from_form(env.params.body)
              outcome = Hotdish::VMs::Disks.grow(vm, env.params.url["disk"], Params.disk_gb(Params.text(fields, "size", "size_gb")), actor(env))
              redirect_with(env, settings(vm), "success", outcome.message)
            end
          end

          post "/vms/:name/disks/:disk/format" do |env|
            VMs.with_vm(env) do |vm|
              outcome = Hotdish::VMs::Disks.format(vm, env.params.url["disk"], actor(env))
              redirect_with(env, settings(vm), "success", outcome.message)
            end
          end

          post "/vms/:name/disks/:disk/remove" do |env|
            VMs.with_vm(env) do |vm|
              disk = env.params.url["disk"]
              Hotdish::VMs::Disks.remove(vm, disk, Params.text(Params.from_form(env.params.body), "confirm_name"), actor(env))
              redirect_with(env, settings(vm), "success", "Removed #{disk} from #{vm.name} and deleted its data.")
            end
          end

          get "/api/v1/vms/:name/disks" do |env|
            Api.vm(env) { |vm| {disks: Hotdish::VMs::Disks.list(vm.id).map { |disk| json(disk) }}.to_json }
          end

          post "/api/v1/vms/:name/disks" do |env|
            Api.vm(env) do |vm|
              fields = Params.from_request(env)
              outcome = Hotdish::VMs::Disks.add(vm, Params.text(fields, "name"), Params.disk_gb(Params.text(fields, "size_gb", "size")), actor(env))
              env.response.status_code = 201
              {disk: json(outcome.disk), message: outcome.message}.to_json
            end
          end

          post "/api/v1/vms/:name/disks/:disk/grow" do |env|
            Api.vm(env) do |vm|
              fields = Params.from_request(env)
              outcome = Hotdish::VMs::Disks.grow(vm, env.params.url["disk"], Params.disk_gb(Params.text(fields, "size_gb", "size")), actor(env))
              {disk: json(outcome.disk), message: outcome.message}.to_json
            end
          end

          post "/api/v1/vms/:name/disks/:disk/format" do |env|
            Api.vm(env) do |vm|
              outcome = Hotdish::VMs::Disks.format(vm, env.params.url["disk"], actor(env))
              {disk: json(outcome.disk), message: outcome.message}.to_json
            end
          end

          post "/api/v1/vms/:name/disks/:disk/remove" do |env|
            Api.vm(env) do |vm|
              Hotdish::VMs::Disks.remove(vm, env.params.url["disk"], Params.text(Params.from_request(env), "confirm_name"), actor(env))
              {ok: true}.to_json
            end
          end
        end

        def self.settings(vm : Hotdish::VMs::VM) : String
          VMPresenter.settings_path(vm.name, "resources", "disks")
        end

        def self.json(disk : Hotdish::VMs::Disks::Disk) : NamedTuple(name: String, size_gb: Int64, target: String, device: String, by_id: String, formatted: Bool, mount_point: String?, waiting_for_start: Bool, created_at: Int64)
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
