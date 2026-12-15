require "./vm_resource_controller"
require "../../vms/service/resize"
require "../../vms/service/limits"
require "../../vms/service/config"

module Hotdish
  module Web
    module Controllers
      class VMConfigurationController < VMResourceController
        def self.routes : Nil
          Amber::Server.router.draw :web do
            route :post, "/vms/:name/resize", Hotdish::Web::Controllers::VMConfigurationController, :resize
            route :post, "/vms/:name/config", Hotdish::Web::Controllers::VMConfigurationController, :change_config
            route :get, "/api/v1/vms/:name/config", Hotdish::Web::Controllers::VMConfigurationController, :api_config
            route :head, "/api/v1/vms/:name/config", Hotdish::Web::Controllers::VMConfigurationController, :api_config
            route :post, "/api/v1/vms/:name/config", Hotdish::Web::Controllers::VMConfigurationController, :api_change_config
            route :post, "/vms/:name/features", Hotdish::Web::Controllers::VMConfigurationController, :enable_features
            route :post, "/vms/:name/limits", Hotdish::Web::Controllers::VMConfigurationController, :set_limits
            route :post, "/api/v1/vms/:name/resize", Hotdish::Web::Controllers::VMConfigurationController, :api_resize
            route :get, "/api/v1/vms/:name/limits", Hotdish::Web::Controllers::VMConfigurationController, :api_limits
            route :head, "/api/v1/vms/:name/limits", Hotdish::Web::Controllers::VMConfigurationController, :api_limits
            route :post, "/api/v1/vms/:name/limits", Hotdish::Web::Controllers::VMConfigurationController, :api_set_limits
            route :get, "/api/v1/vms/:name/features", Hotdish::Web::Controllers::VMConfigurationController, :api_features
            route :head, "/api/v1/vms/:name/features", Hotdish::Web::Controllers::VMConfigurationController, :api_features
            route :post, "/api/v1/vms/:name/features", Hotdish::Web::Controllers::VMConfigurationController, :api_enable_features
          end
        end

        def api_config : String
          Api.vm(context) { |vm| config_json(vm, Hotdish::VMs::Service.config(vm)).to_json }
        end

        def api_change_config : String
          Api.vm(context) do |vm|
            fields = Params.from_request(context)
            result = Hotdish::VMs::Service.change_config(vm, Params.text(fields, "cpu_mode"), Params.flag(fields, "watchdog"), Params.flag(fields, "autostart"), actor(context), Params.flag(fields, "return_memory"), Params.text(fields, "numa_node"), Params.flag(fields, "numa_strict"))
            config_json(vm, result.config).merge({ok: true, notes: result.notes}).to_json
          end
        end

        def api_resize : String
          Api.vm(context) do |vm|
            change = Params.resize(Params.from_request(context))
            job_id = Hotdish::VMs::Service.resize(vm, change.vcpus, change.ram_mb, change.disk_gb, change.restart, actor(context))
            {ok: true, job_id: job_id, vm: Presenters::VMPresenter.current_json(vm)}.to_json
          end
        end

        def api_limits : String
          Api.vm(context) { |vm| {limits: Hotdish::VMs::Service.limits(vm)}.to_json }
        end

        def api_set_limits : String
          Api.vm(context) do |vm|
            limits = Params.limits(Params.from_request(context), Hotdish::VMs::Service.limits(vm))
            {ok: true, limits: Hotdish::VMs::Service.set_limits(vm, limits, actor(context))}.to_json
          end
        end

        def api_features : String
          Api.vm(context) { |vm| {features: Hotdish::VMs::Service.features(vm)}.to_json }
        end

        def api_enable_features : String
          Api.vm(context) do |vm|
            features = Hotdish::VMs::Service.enable_features(vm, actor(context))
            {ok: true, features: features, restart_needed: features.pending_restart}.to_json
          end
        end

        def resize : String
          with_vm do |vm|
            change = Params.resize(Params.from_form(RequestData.form(context)))
            job_id = Hotdish::VMs::Service.resize(vm, change.vcpus, change.ram_mb, change.disk_gb, change.restart, actor(context))
            if job_id
              redirect_with(context, "/jobs/#{job_id}", "success", "Resized #{vm.name}. Restarting it now.")
            else
              redirect_with(context, back_path(vm), "success", "Saved. The vCPU and RAM changes wait for #{vm.name} to restart. The top of the page lists what's waiting.")
            end
          end
        end

        def set_limits : String
          with_vm do |vm|
            limits = Params.limits(Params.from_form(RequestData.form(context)), Hotdish::VMs::Service.limits(vm))
            Hotdish::VMs::Service.set_limits(vm, limits, actor(context))
            message = limits.none? ? "#{vm.name} has no speed limits now." : "Saved. Speed limits are in effect on #{vm.name}."
            redirect_with(context, Presenters::VMPresenter.settings_path(vm.name, "resources", "speed-limits"), "success", message)
          end
        end

        def enable_features : String
          with_vm do |vm|
            features = Hotdish::VMs::Service.enable_features(vm, actor(context))
            message = if features.pending_restart
                        "Saved. The new features apply the next time #{vm.name} is fully stopped and started. A reboot doesn't count, so use Stop, then Start."
                      elsif features.running
                        "Saved. #{vm.name} is already running with the new features."
                      else
                        "Saved. #{vm.name} picks up the new features when it starts."
                      end
            redirect_with(context, Presenters::VMPresenter.settings_path(vm.name, "setup", "vm-setup"), "success", message)
          end
        end

        def config_json(vm : Hotdish::VMs::VM, config : HostTypes::VmConfig) : NamedTuple
          pending = Hotdish::VMs::Pending.record(vm, config)
          addresses = Hotdish::VMs::IpPool.addresses_for(vm.id)
          dns = Hotdish::VMs::VmDns.for(vm.id)
          nodes = config.numa_nodes || [] of HostTypes::NumaNode
          node = config.saved.numa_node(nodes)
          {
            config:    config,
            pending:   {changes: pending.changes, checked_at: pending.checked_at},
            restart:   Hotdish::VMs::Restarts.find?(vm.id),
            dns:       {override: dns, servers: Hotdish::VMs::VmDns.effective(addresses, dns)},
            placement: {
              node:   node.try(&.id),
              strict: node ? config.saved.placement.strict? : nil,
              custom: config.saved.placement.pinned? && node.nil?,
              label:  Hotdish::VMs::Pending.placement_label(config.saved, nodes),
            },
          }
        end

        def change_config : String
          with_vm do |vm|
            fields = Params.from_form(RequestData.form(context))
            result = Hotdish::VMs::Service.change_config(vm, Params.text(fields, "cpu_mode"), Params.flag(fields, "watchdog"), Params.flag(fields, "autostart"), actor(context), Params.flag(fields, "return_memory"), Params.text(fields, "numa_node"), Params.flag(fields, "numa_strict"))
            message = result.pending.waiting? ? "Saved. The changes wait for #{vm.name} to restart. The top of the page lists what's waiting." : "Saved."
            message = ([message] + result.notes.map { |note| Presenters::VMPresenter.sentence(note) }).join(" ")
            redirect_with(context, Presenters::VMPresenter.settings_path(vm.name, "setup", "vm-config"), result.notes.empty? ? "success" : "warning", message)
          end
        end
      end
    end
  end
end
