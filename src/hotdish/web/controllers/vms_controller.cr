require "./vm_resource_controller"
require "../controller"
require "json"
require "uri"
require "../helpers"
require "../params"
require "../presenters/records"
require "../presenters/vm_page"
require "../presenters/chart_controls"
require "../presenters/vm_details"
require "../presenters/vm_creation"
require "../presenters/vm_move"
require "../presenters/job_text"
require "../presenters/vm_presenter"
require "../presenters/vm_events"
require "../api"
require "../pages"
require "../presenters/delete_preview"
require "../presenters/setup_steps"
require "../presenters/vm_list"
require "../bulk_actions"
require "../presenters/placement_presenter"
require "../presenters/new_vm_sections"
require "../../vms/service"
require "../../vms/import"
require "../../vms/service/guest"
require "../../vms/service/resize"
require "../../vms/service/run_scripts"
require "../../vms/service/integrations"
require "../../vms/service/reinstall"
require "../../vms/move"
require "../../vms/service/password"
require "../../vms/service/setup"
require "../../vms/service/limits"
require "../../vms/service/config"
require "../../vms/restarts"
require "../../firewalls"

module Hotdish
  module Web
    module Controllers
      class VMsController < VMResourceController
        Log = ::Log.for("web.vms")

        def self.routes : Nil
          Amber::Server.router.draw :web do
            route :get, "/vms", Hotdish::Web::Controllers::VMsController, :index
            route :head, "/vms", Hotdish::Web::Controllers::VMsController, :index
            route :get, "/vms/new", Hotdish::Web::Controllers::VMsController, :new_vm
            route :head, "/vms/new", Hotdish::Web::Controllers::VMsController, :new_vm
            route :get, "/vms/new/name", Hotdish::Web::Controllers::VMsController, :suggest_name
            route :head, "/vms/new/name", Hotdish::Web::Controllers::VMsController, :suggest_name
            route :post, "/vms", Hotdish::Web::Controllers::VMsController, :create
            route :post, "/vms/bulk", Hotdish::Web::Controllers::VMsController, :bulk
            route :post, "/api/v1/vms/bulk", Hotdish::Web::Controllers::VMsController, :api_bulk
            route :get, "/vms/:name", Hotdish::Web::Controllers::VMsController, :show
            route :head, "/vms/:name", Hotdish::Web::Controllers::VMsController, :show
            route :get, "/vms/:name/settings/:section", Hotdish::Web::Controllers::VMsController, :show
            route :head, "/vms/:name/settings/:section", Hotdish::Web::Controllers::VMsController, :show
            route :post, "/vms/:name/start", Hotdish::Web::Controllers::VMsController, :start
            route :post, "/vms/:name/stop", Hotdish::Web::Controllers::VMsController, :stop
            route :post, "/vms/:name/force-off", Hotdish::Web::Controllers::VMsController, :force_off
            route :post, "/vms/:name/reboot", Hotdish::Web::Controllers::VMsController, :reboot
            route :post, "/vms/:name/protect", Hotdish::Web::Controllers::VMsController, :protect
            route :post, "/vms/:name/notes", Hotdish::Web::Controllers::VMsController, :notes
            route :post, "/vms/:name/resize", Hotdish::Web::Controllers::VMsController, :resize
            route :post, "/vms/:name/ip", Hotdish::Web::Controllers::VMsController, :change_ip
            route :post, "/vms/:name/ips", Hotdish::Web::Controllers::VMsController, :add_ip
            route :post, "/vms/:name/ips/remove", Hotdish::Web::Controllers::VMsController, :remove_ip
            route :post, "/vms/:name/run", Hotdish::Web::Controllers::VMsController, :run
            route :post, "/vms/:name/run-scripts", Hotdish::Web::Controllers::VMsController, :run_scripts
            route :post, "/vms/:name/integrations/:integration/install", Hotdish::Web::Controllers::VMsController, :install_integration
            route :post, "/vms/:name/integrations/:integration/remove", Hotdish::Web::Controllers::VMsController, :remove_integration
            route :post, "/vms/:name/firewalls", Hotdish::Web::Controllers::VMsController, :firewalls
            route :post, "/vms/:name/firewalls/retry", Hotdish::Web::Controllers::VMsController, :retry_firewalls
            route :post, "/vms/:name/ssh-keys/:key_id/push", Hotdish::Web::Controllers::VMsController, :push_ssh_key
            route :post, "/vms/:name/ssh-keys/:key_id/revoke", Hotdish::Web::Controllers::VMsController, :revoke_ssh_key
            route :post, "/vms/:name/password", Hotdish::Web::Controllers::VMsController, :reset_password
            route :post, "/vms/:name/password/remove", Hotdish::Web::Controllers::VMsController, :remove_password
            route :post, "/vms/:name/delete", Hotdish::Web::Controllers::VMsController, :delete
            route :post, "/vms/:name/cleanup", Hotdish::Web::Controllers::VMsController, :cleanup
            route :post, "/vms/:name/reinstall", Hotdish::Web::Controllers::VMsController, :reinstall
            route :get, "/vms/:name/move", Hotdish::Web::Controllers::VMsController, :move_page
            route :head, "/vms/:name/move", Hotdish::Web::Controllers::VMsController, :move_page
            route :post, "/vms/:name/move", Hotdish::Web::Controllers::VMsController, :move
            route :get, "/api/v1/vms/:name/move", Hotdish::Web::Controllers::VMsController, :api_move_destinations
            route :head, "/api/v1/vms/:name/move", Hotdish::Web::Controllers::VMsController, :api_move_destinations
            route :get, "/api/v1/vms/:name/move/check", Hotdish::Web::Controllers::VMsController, :api_check_move
            route :head, "/api/v1/vms/:name/move/check", Hotdish::Web::Controllers::VMsController, :api_check_move
            route :post, "/api/v1/vms/:name/move", Hotdish::Web::Controllers::VMsController, :api_move
            route :post, "/vms/:name/config", Hotdish::Web::Controllers::VMsController, :change_config
            route :post, "/vms/:name/dns", Hotdish::Web::Controllers::VMsController, :set_dns
            route :post, "/vms/:name/restart", Hotdish::Web::Controllers::VMsController, :restart_now
            route :post, "/vms/:name/restart/schedule", Hotdish::Web::Controllers::VMsController, :schedule_restart
            route :post, "/vms/:name/restart/cancel", Hotdish::Web::Controllers::VMsController, :cancel_restart
            route :get, "/api/v1/vms/:name/events", Hotdish::Web::Controllers::VMsController, :api_events
            route :head, "/api/v1/vms/:name/events", Hotdish::Web::Controllers::VMsController, :api_events
            route :get, "/api/v1/vms/:name/config", Hotdish::Web::Controllers::VMsController, :api_config
            route :head, "/api/v1/vms/:name/config", Hotdish::Web::Controllers::VMsController, :api_config
            route :post, "/api/v1/vms/:name/config", Hotdish::Web::Controllers::VMsController, :api_change_config
            route :post, "/api/v1/vms/:name/dns", Hotdish::Web::Controllers::VMsController, :api_dns
            route :post, "/api/v1/vms/:name/restart", Hotdish::Web::Controllers::VMsController, :api_restart
            route :post, "/api/v1/vms/:name/restart/cancel", Hotdish::Web::Controllers::VMsController, :api_restart_cancel
            route :post, "/vms/:name/features", Hotdish::Web::Controllers::VMsController, :enable_features
            route :post, "/vms/:name/limits", Hotdish::Web::Controllers::VMsController, :set_limits
            route :get, "/api/v1/vms", Hotdish::Web::Controllers::VMsController, :api_index
            route :head, "/api/v1/vms", Hotdish::Web::Controllers::VMsController, :api_index
            route :get, "/api/v1/os", Hotdish::Web::Controllers::VMsController, :api_os
            route :head, "/api/v1/os", Hotdish::Web::Controllers::VMsController, :api_os
            route :get, "/api/v1/vms/placement", Hotdish::Web::Controllers::VMsController, :api_placement
            route :head, "/api/v1/vms/placement", Hotdish::Web::Controllers::VMsController, :api_placement
            route :get, "/api/v1/vms/:name", Hotdish::Web::Controllers::VMsController, :api_show
            route :head, "/api/v1/vms/:name", Hotdish::Web::Controllers::VMsController, :api_show
            route :post, "/api/v1/vms", Hotdish::Web::Controllers::VMsController, :api_create
            route :post, "/api/v1/vms/:name/start", Hotdish::Web::Controllers::VMsController, :api_start
            route :post, "/api/v1/vms/:name/stop", Hotdish::Web::Controllers::VMsController, :api_stop
            route :post, "/api/v1/vms/:name/force-off", Hotdish::Web::Controllers::VMsController, :api_force_off
            route :post, "/api/v1/vms/:name/reboot", Hotdish::Web::Controllers::VMsController, :api_reboot
            route :post, "/api/v1/vms/:name/resize", Hotdish::Web::Controllers::VMsController, :api_resize
            route :post, "/api/v1/vms/:name/ip", Hotdish::Web::Controllers::VMsController, :api_change_ip
            route :post, "/api/v1/vms/:name/ips", Hotdish::Web::Controllers::VMsController, :api_add_ip
            route :post, "/api/v1/vms/:name/ips/remove", Hotdish::Web::Controllers::VMsController, :api_remove_ip
            route :post, "/api/v1/vms/:name/exec", Hotdish::Web::Controllers::VMsController, :api_exec
            route :get, "/api/v1/vms/:name/integrations", Hotdish::Web::Controllers::VMsController, :api_integrations
            route :head, "/api/v1/vms/:name/integrations", Hotdish::Web::Controllers::VMsController, :api_integrations
            route :post, "/api/v1/vms/:name/integrations/:integration/install", Hotdish::Web::Controllers::VMsController, :api_install_integration
            route :post, "/api/v1/vms/:name/integrations/:integration/remove", Hotdish::Web::Controllers::VMsController, :api_remove_integration
            route :post, "/api/v1/vms/:name/run-scripts", Hotdish::Web::Controllers::VMsController, :api_run_scripts
            route :get, "/api/v1/vms/:name/delete-preview", Hotdish::Web::Controllers::VMsController, :api_delete_preview
            route :head, "/api/v1/vms/:name/delete-preview", Hotdish::Web::Controllers::VMsController, :api_delete_preview
            route :post, "/api/v1/vms/:name/delete", Hotdish::Web::Controllers::VMsController, :api_delete
            route :post, "/api/v1/vms/:name/cleanup", Hotdish::Web::Controllers::VMsController, :api_cleanup
            route :post, "/api/v1/vms/:name/reinstall", Hotdish::Web::Controllers::VMsController, :api_reinstall
            route :get, "/api/v1/vms/:name/limits", Hotdish::Web::Controllers::VMsController, :api_limits
            route :head, "/api/v1/vms/:name/limits", Hotdish::Web::Controllers::VMsController, :api_limits
            route :post, "/api/v1/vms/:name/limits", Hotdish::Web::Controllers::VMsController, :api_set_limits
            route :get, "/api/v1/vms/:name/features", Hotdish::Web::Controllers::VMsController, :api_features
            route :head, "/api/v1/vms/:name/features", Hotdish::Web::Controllers::VMsController, :api_features
            route :post, "/api/v1/vms/:name/features", Hotdish::Web::Controllers::VMsController, :api_enable_features
            route :post, "/api/v1/vms/:name/protect", Hotdish::Web::Controllers::VMsController, :api_protect
            route :post, "/api/v1/vms/:name/notes", Hotdish::Web::Controllers::VMsController, :api_notes
            route :get, "/api/v1/vms/:name/firewalls", Hotdish::Web::Controllers::VMsController, :api_firewalls
            route :head, "/api/v1/vms/:name/firewalls", Hotdish::Web::Controllers::VMsController, :api_firewalls
            route :post, "/api/v1/vms/:name/firewalls", Hotdish::Web::Controllers::VMsController, :api_assign_firewalls
            route :post, "/api/v1/vms/:name/ssh-keys/:key_id/push", Hotdish::Web::Controllers::VMsController, :api_push_ssh_key
            route :post, "/api/v1/vms/:name/ssh-keys/:key_id/revoke", Hotdish::Web::Controllers::VMsController, :api_revoke_ssh_key
            route :post, "/api/v1/vms/:name/password", Hotdish::Web::Controllers::VMsController, :api_reset_password
            route :post, "/api/v1/vms/:name/password/remove", Hotdish::Web::Controllers::VMsController, :api_remove_password
          end
        end

        def self.page_routes : Nil
          Amber::Server.router.draw :web do
            route :get, "/vms/:name/:tab", Hotdish::Web::Controllers::VMsController, :show
            route :head, "/vms/:name/:tab", Hotdish::Web::Controllers::VMsController, :show
          end
        end

        def new_vm : String
          wanted = request.query_params["host"]?.try(&.strip).presence
          host_id = wanted.try { |value| Presenters::VMPresenter.host_rows.find { |row| row.id.to_s == value || row.name == value }.try(&.id) }
          new_page(Forms::CreateForm.defaults.copy_with(name: Hotdish::VMs::NameIdeas.suggest, host_id: host_id))
        end

        def suggest_name : String
          response.content_type = "text/plain"
          response.headers["Cache-Control"] = "no-store"
          Hotdish::VMs::NameIdeas.suggest
        end

        def start : String
          power("start")
        end

        def stop : String
          power("stop")
        end

        def force_off : String
          power("force-off")
        end

        def reboot : String
          power("reboot")
        end

        def install_integration : String
          integration(install: true)
        end

        def remove_integration : String
          integration(install: false)
        end

        def push_ssh_key : String
          ssh_key(true)
        end

        def revoke_ssh_key : String
          ssh_key(false)
        end

        def api_move_destinations : String
          Api.vm(context) do |vm|
            {vm: vm.name, host_id: vm.host_id, host: Hotdish::VMs::Move.host_name(vm.host_id), destinations: Hotdish::VMs::Move.destinations(vm)}.to_json
          end
        end

        def api_check_move : String
          Api.vm(context) do |vm|
            fields = Params.from_form(request.query_params)
            host_id = Params.existing_host_id(fields)
            probe = Params.bool(Params.text(fields, "probe"), true)
            {plan: Hotdish::VMs::Move.check(vm, host_id, Params.text(fields, "address"), probe)}.to_json
          end
        end

        def api_move : String
          Api.vm(context) do |vm|
            fields = Params.from_request(context)
            host_id = Params.existing_host_id(fields)
            force_off = Params.bool(Params.text(fields, "force_off"), false)
            by_hand = Params.bool(Params.text(fields, "network_by_hand"), false)
            job_id = Hotdish::VMs::Move.start(vm, host_id, Params.text(fields, "address"), force_off, Params.confirm_name(fields), actor(context), by_hand)
            response.status_code = 202
            {job_id: job_id}.to_json
          end
        end

        def api_events : String
          Api.vm(context) do |vm|
            from, to = Presenters::VmEvents.window(request.query_params["from"]?, request.query_params["to"]?)
            {events: Presenters::VmEvents.for(vm, from, to)}.to_json
          rescue error : Presenters::VmEvents::SpanError
            Api.fail(context, 400, error.message.to_s)
          end
        end

        def api_config : String
          Api.vm(context) { |vm| config_json(vm, Hotdish::VMs::Service.config(vm)).to_json }
        end

        def api_change_config : String
          Api.vm(context) do |vm|
            fields = Params.from_request(context)
            result = Hotdish::VMs::Service.change_config(vm, Params.text(fields, "cpu_mode"), Params.flag(fields, "watchdog"), Params.flag(fields, "autostart"), actor(context), Params.flag(fields, "return_memory"))
            config_json(vm, result.config).merge({ok: true, notes: result.notes}).to_json
          end
        end

        def api_dns : String
          Api.vm(context) do |vm|
            fields = Params.from_request(context)
            job_id = Hotdish::VMs::Service.set_dns(vm, Params.words(fields, "dns"), actor(context))
            {ok: true, job_id: job_id}.to_json
          end
        end

        def api_restart : String
          Api.vm(context) do |vm|
            if at = Params.restart_at(Params.from_request(context))
              scheduled = Hotdish::VMs::Restarts.schedule(vm, at, actor(context))
              {ok: true, restart: scheduled}.to_json
            else
              {ok: true, job_id: Hotdish::VMs::Service.restart(vm, actor(context))}.to_json
            end
          end
        end

        def api_restart_cancel : String
          Api.vm(context) do |vm|
            Hotdish::VMs::Restarts.cancel(vm, actor(context))
            {ok: true}.to_json
          end
        end

        def api_index : String
          Api.call(context) { {vms: Presenters::VMPresenter.rows(Hotdish::VMs::Repo.all).map { |row| Presenters::VMPresenter.json(row) }}.to_json }
        end

        def api_os : String
          Api.call(context) { {os: Presenters::VMPresenter.os_json}.to_json }
        end

        def api_placement : String
          Api.call(context) do
            response.headers["Cache-Control"] = "no-store"
            fields = Params.from_form(request.query_params)
            Presenters::PlacementPresenter.from_fields(fields, Presenters::VMPresenter.host_rows).to_json
          end
        end

        def api_show : String
          Api.vm(context) { |vm| {vm: Presenters::VMPresenter.current_json(vm)}.to_json }
        end

        def api_create : String
          Api.call(context) do
            fields = Params.from_request(context)
            choice = Params.password_choice(fields)
            vm, job_id = Hotdish::VMs::Service.create(Params.create(fields, choice), actor(context))
            response.status_code = 201
            if generated = choice.generated
              response.headers["Cache-Control"] = "no-store"
              {job_id: job_id, vm: Presenters::VMPresenter.current_json(vm), password: generated}.to_json
            else
              {job_id: job_id, vm: Presenters::VMPresenter.current_json(vm)}.to_json
            end
          end
        end

        def api_start : String
          api_power("start")
        end

        def api_stop : String
          api_power("stop")
        end

        def api_force_off : String
          api_power("force-off")
        end

        def api_reboot : String
          api_power("reboot")
        end

        def api_resize : String
          Api.vm(context) do |vm|
            change = Params.resize(Params.from_request(context))
            job_id = Hotdish::VMs::Service.resize(vm, change.vcpus, change.ram_mb, change.disk_gb, change.restart, actor(context))
            {ok: true, job_id: job_id, vm: Presenters::VMPresenter.current_json(vm)}.to_json
          end
        end

        def api_change_ip : String
          Api.vm(context) do |vm|
            fields = Params.from_request(context)
            job_id = Hotdish::VMs::Service.change_ip(vm, Params.address(fields), actor(context), Params.family(fields))
            {job_id: job_id}.to_json
          end
        end

        def api_add_ip : String
          Api.vm(context) do |vm|
            fields = Params.from_request(context)
            job_id = Hotdish::VMs::Service.add_ip(vm, Params.address(fields), actor(context), Params.family(fields))
            response.status_code = 202
            {job_id: job_id}.to_json
          end
        end

        def api_remove_ip : String
          Api.vm(context) do |vm|
            address = Params.text(Params.from_request(context), "address") || raise Hotdish::VMs::ValidationError.new("say which address to remove")
            job_id = Hotdish::VMs::Service.remove_ip(vm, address, actor(context))
            response.status_code = 202
            {job_id: job_id}.to_json
          end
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

        def api_delete_preview : String
          Api.vm(context) do |vm|
            host_name = Hotdish::Hosts.get?(vm.host_id).try(&.name) || "its host"
            Hotdish::Web::Presenters::DeletePreview.build(vm, host_name).to_json
          end
        end

        def api_delete : String
          Api.vm(context) do |vm|
            job_id = Hotdish::VMs::Service.delete(vm, Params.confirm_name(Params.from_request(context)), actor(context))
            {job_id: job_id}.to_json
          end
        end

        def api_cleanup : String
          Api.vm(context) do |vm|
            job_id = Hotdish::VMs::Service.cleanup(vm, Params.confirm_name(Params.from_request(context)), actor(context))
            {job_id: job_id}.to_json
          end
        end

        def api_reinstall : String
          Api.vm(context) do |vm|
            fields = Params.from_request(context)
            job_id = Hotdish::VMs::Service.reinstall(vm, Params.reinstall(fields), Params.confirm_name(fields), actor(context))
            response.status_code = 202
            {job_id: job_id}.to_json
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

        def api_protect : String
          Api.vm(context) do |vm|
            fields = Params.from_request(context)
            on = Params.bool(Params.text(fields, "protected"), true)
            Hotdish::VMs::Service.set_protected(vm, on, Params.text(fields, "confirm_name", "typed_name"), actor(context))
            {ok: true, vm: Presenters::VMPresenter.current_json(vm)}.to_json
          end
        end

        def api_notes : String
          Api.vm(context) do |vm|
            value = Params.from_request(context)["notes"]?
            Hotdish::VMs::Service.update_notes(vm, value.is_a?(String) ? value : "", actor(context))
            {ok: true, vm: Presenters::VMPresenter.current_json(vm)}.to_json
          end
        end

        def api_firewalls : String
          Api.vm(context) { |vm| firewalls_json(vm).to_json }
        end

        def api_assign_firewalls : String
          Api.vm(context) do |vm|
            job_id = Hotdish::Firewalls::Service.assign(vm, Params.firewall_ids(Params.from_request(context)), actor(context))
            response.status_code = 202
            {job_id: job_id}.to_json
          end
        end

        def api_push_ssh_key : String
          api_ssh_key(true)
        end

        def api_revoke_ssh_key : String
          api_ssh_key(false)
        end

        def api_reset_password : String
          Api.vm(context) do |vm|
            choice = Params.password_choice(Params.from_request(context))
            Hotdish::VMs::Service.reset_password(vm, choice.password, choice.password_hash, actor(context), !choice.generated.nil?)
            if generated = choice.generated
              response.headers["Cache-Control"] = "no-store"
              {ok: true, password: generated}.to_json
            else
              {ok: true}.to_json
            end
          end
        end

        def api_remove_password : String
          Api.vm(context) do |vm|
            Hotdish::VMs::Service.remove_password(vm, actor(context))
            {ok: true}.to_json
          end
        end

        def firewalls_json(vm : Hotdish::VMs::VM) : NamedTuple
          status, error = Hotdish::Firewalls::Service.status(vm.id)
          {
            firewalls: Hotdish::Firewalls::Repo.for_vm(vm.id).map { |firewall| {id: firewall.id, name: firewall.name} },
            status:    status.to_s.downcase,
            error:     error,
            rules:     Hotdish::Firewalls::Repo.desired(vm.id),
          }
        end

        def api_power(action : String) : String
          Api.vm(context) do |vm|
            run_power(vm, action)
            {ok: true, vm: Presenters::VMPresenter.current_json(vm)}.to_json
          end
        end

        def api_ssh_key(push : Bool) : String
          Api.vm(context) do |vm|
            key_id = request.matched_route.params["key_id"].to_i64? || raise Hotdish::VMs::ValidationError.new("#{request.matched_route.params["key_id"]} isn't an SSH key id")
            if push
              Hotdish::VMs::Service.push_ssh_key(vm, key_id, actor(context))
            else
              Hotdish::VMs::Service.revoke_ssh_key(vm, key_id, actor(context))
            end
            {ok: true}.to_json
          end
        end

        def run_power(vm : Hotdish::VMs::VM, action : String) : Nil
          case action
          when "start"     then Hotdish::VMs::Service.start(vm, actor(context))
          when "stop"      then Hotdish::VMs::Service.stop(vm, actor(context))
          when "force-off" then Hotdish::VMs::Service.force_off(vm, actor(context))
          when "reboot"    then Hotdish::VMs::Service.reboot(vm, actor(context))
          end
        end

        def index : String
          title = "VMs"
          nav = "vms"
          hosts = Presenters::VMPresenter.host_rows
          list = Presenters::VmList::Params.from(request.query_params)
          os_labels = Presenters::VMPresenter.os_labels
          now = Time.utc.to_unix
          all_rows = Presenters::VMPresenter.rows(Hotdish::VMs::Repo.all)
          systems = Presenters::VmList.systems(all_rows, os_labels)
          systems << list.system unless list.system.empty? || systems.includes?(list.system)
          counts = {
            "all"       => all_rows.size,
            "running"   => all_rows.count { |row| row.state == "running" },
            "stopped"   => all_rows.count { |row| row.state == "shut_off" },
            "attention" => all_rows.count(&.needs_attention?),
          }
          rows = Presenters::VmList.sort(Presenters::VmList.filter(all_rows, list, os_labels, now), list)
          filtered = list.filtered?
          since = Hotdish::VMs::Repo.state_changed_all
          failed_times = Presenters::VmList.failed_at(rows.select(&.backup_failed).map(&.vm.id))
          step_notes = rows.select { |row| row.state == "provisioning" }.to_h { |row| {row.vm.id, Presenters::SetupSteps.progress_for(row.vm, Presenters::VmList.os_label(row, os_labels))} }
          left_alone = Hotdish::VMs::Import.ignored
          skipped = left_alone.map(&.uuid).to_set
          outside = hosts.flat_map do |host|
            report = Hotdish::VMs::Drift.last_report(host.id).try(&.[0])
            domains = report ? report.unknown_domains.reject { |domain| skipped.includes?(domain.uuid) } : [] of Hotdish::HostTypes::DomainInfo
            domains.map { |domain| {host, domain} }
          end
          host_names = hosts.to_h { |host| {host.id, host.name} }
          context.page.scripts = "js/vms.js js/vm_list.js"
          extra_disks = Hotdish::VMs::Disks.totals
          search_filters = list.to_h.reject("q")
          host_filter_name = hosts.find { |entry| entry.id == list.host }.try(&.name)
          application_layout = Presenters::ApplicationLayout.load(context)
          render "vms/index.ecr"
        end

        def bulk : String
          fields = Params.from_form(RequestData.form(context))
          back = Presenters::VmList::Params.from(RequestData.form(context)).path
          begin
            outcome = BulkActions.run(Params.text(fields, "action") || "", Params.list(fields, "vm_names") || [] of String, actor(context))
            redirect_with(context, back, outcome.flash_kind, outcome.flash_text)
          rescue error : Hotdish::VMs::ValidationError
            redirect_with(context, back, "danger", Presenters::VMPresenter.sentence(error.message))
          end
        end

        def api_bulk : String
          Api.call(context) do
            fields = Params.from_request(context)
            BulkActions.run(Params.text(fields, "action") || "", Params.list(fields, "vm_names") || [] of String, actor(context)).to_json
          end
        end

        def new_page(form : Forms::CreateForm = Forms::CreateForm.defaults, errors : Array(String) = [] of String) : String
          title = "New VM"
          nav = "vms"
          hosts = Presenters::VMPresenter.host_rows
          open_ids = hosts.select(&.accepts_new_vms).map(&.id).to_set
          images = Hotdish::VMs::Images.enabled
          saved_scripts = Hotdish::VMs::Scripts.all.reject(&.builtin?)
          firewalls = Hotdish::Firewalls::Repo.all
          keys = Hotdish::SSHKeys.all
          free_addresses, ip_truncated = Presenters::VMPresenter.free_addresses(nil)
          free_addresses = free_addresses.select { |free| open_ids.includes?(free.host_id) }
          private_choices = Presenters::VMPresenter.private_choices.select { |choice| open_ids.includes?(choice.host_id) }
          placement = Presenters::PlacementPresenter.for_form(form, hosts)
          context.page.scripts = "js/vms.js js/new_vm.js"
          creation = Presenters::VMCreation.new(form, errors, hosts, keys, free_addresses, private_choices, firewalls, saved_scripts, placement)
          application_layout = Presenters::ApplicationLayout.load(context)
          render "vms/new.ecr"
        end

        def create : String
          fields = Params.from_form(RequestData.form(context))
          begin
            choice = Params.password_choice(fields)
            params = Params.create(fields, choice)
            vm, _job_id = Hotdish::VMs::Service.create(params, actor(context))
            if generated = choice.generated
              flash(context, "success", "Creating #{vm.name}.")
              return password_page(vm, generated, true, params.ssh_password)
            end
            redirect_with(context, Presenters::VMPresenter.path(vm.name), "success", "Creating #{vm.name}.")
          rescue error : Hotdish::VMs::CapacityError
            response.status_code = 409
            new_page(Forms::CreateForm.from_fields(fields), error.reasons.map { |reason| Presenters::VMPresenter.sentence(reason) })
          rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
            Log.warn { "couldn't create a VM: #{error.message}" }
            response.status_code = Api.status_for(error)
            new_page(Forms::CreateForm.from_fields(fields), [Presenters::VMPresenter.sentence(error.message)])
          end
        end

        def show(error : String? = nil, agent_dead : Bool = false, forced_tab : String? = nil) : String
          name = request.matched_route.params["name"]
          vm = Hotdish::VMs::Repo.find_by_name?(name)
          return vm_not_found(name) unless vm
          section = request.matched_route.params["section"]?
          tab = section ? "settings" : request.matched_route.params["tab"]?
          unless forced_tab
            if target = Presenters::VMPresenter.redirect_for(vm.name, tab, section, context.request.query_params)
              Web.redirect(context, target, 301)
              return ""
            end
            unless Presenters::VMPresenter.page_exists?(tab, section)
              return Pages.not_found(context, "vms", "Page not found", "#{vm.name} doesn't have that page.", Presenters::VMPresenter.path(vm.name), "Back to #{vm.name}")
            end
          end
          page = Presenters::VMPresenter.page(vm, forced_tab || tab || "overview", request.query_params["range"]? || "", request.query_params["month"]?, request.query_params["from"]?, request.query_params["to"]?, section)
          page.error = error
          page.agent_dead = agent_dead
          title = vm.name
          nav = "vms"
          context.page.scripts = "vendor/uplot/uPlot.iife.min.js js/charts.js js/vms.js js/system.js"
          context.page.scripts = "#{context.page.scripts} js/setup_steps.js" if vm.provisioning? && page.active_job
          context.page.styles = "vendor/uplot/uPlot.min.css"
          details = Presenters::VMDetails.new(page, request.query_params)
          chart_controls = Presenters::ChartControls.build(page.range, page.charts, page.bandwidth)
          context.page.scripts = "#{context.page.scripts} js/backups.js" if page.tab == "protect" && !vm.failed? && !(vm.provisioning? && page.active_job)
          application_layout = Presenters::ApplicationLayout.load(context)
          render "vms/show.ecr"
        end

        def power(action : String) : String
          with_vm do |vm|
            run_power(vm, action)
            message = case action
                      when "start"     then "Starting #{vm.name}."
                      when "stop"      then "Shutting down #{vm.name}."
                      when "force-off" then "Forced #{vm.name} off."
                      else                  "Rebooting #{vm.name}."
                      end
            redirect_with(context, back_path(vm), "success", message)
          end
        end

        def protect : String
          with_vm do |vm|
            fields = Params.from_form(RequestData.form(context))
            on = Params.bool(Params.text(fields, "protected"), true)
            Hotdish::VMs::Service.set_protected(vm, on, Params.text(fields, "confirm_name"), actor(context))
            redirect_with(context, back_path(vm), "success", on ? "#{vm.name} is protected. Stop, force off, reinstall, delete, restore in place and snapshot roll-back are blocked until you turn protection off." : "Protection is off on #{vm.name}. Everything protection blocked works on it again.")
          end
        end

        def notes : String
          with_vm do |vm|
            Hotdish::VMs::Service.update_notes(vm, RequestData.form(context)["notes"]? || "", actor(context))
            redirect_with(context, back_path(vm), "success", "Saved the notes for #{vm.name}.")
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

        def change_ip : String
          with_vm do |vm|
            fields = Params.from_form(RequestData.form(context))
            job_id = Hotdish::VMs::Service.change_ip(vm, Params.address(fields), actor(context), Params.family(fields))
            redirect_with(context, Presenters::VMPresenter.path(vm.name), "success", "Changing the address of #{vm.name} (job #{job_id}).")
          rescue error : Hotdish::VMs::AgentDeadError
            response.status_code = 409
            show(Presenters::VMPresenter.sentence(error.message), true, "network")
          end
        end

        def add_ip : String
          with_vm do |vm|
            fields = Params.from_form(RequestData.form(context))
            job_id = Hotdish::VMs::Service.add_ip(vm, Params.address(fields), actor(context), Params.family(fields))
            redirect_with(context, "/jobs/#{job_id}", "success", "Adding another address to #{vm.name}.")
          end
        end

        def remove_ip : String
          with_vm do |vm|
            address = Params.text(Params.from_form(RequestData.form(context)), "address") || raise Hotdish::VMs::ValidationError.new("say which address to remove")
            job_id = Hotdish::VMs::Service.remove_ip(vm, address, actor(context))
            redirect_with(context, "/jobs/#{job_id}", "success", "Removing #{address} from #{vm.name}.")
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

        def firewalls : String
          with_vm do |vm|
            ids = Params.firewall_ids(Params.from_form(RequestData.form(context)))
            job_id = Hotdish::Firewalls::Service.assign(vm, ids, actor(context))
            message = ids.empty? ? "Taking the firewall off #{vm.name} (job #{job_id})." : "Updating the firewall on #{vm.name} (job #{job_id})."
            redirect_with(context, Presenters::VMPresenter.path(vm.name, "/network#firewall"), "success", message)
          end
        end

        def retry_firewalls : String
          with_vm do |vm|
            job_id = Hotdish::Firewalls::Service.retry(vm, actor(context))
            redirect_with(context, Presenters::VMPresenter.path(vm.name, "/network#firewall"), "success", "Retrying the firewall on #{vm.name} (job #{job_id}).")
          end
        end

        def ssh_key(push : Bool) : String
          with_vm do |vm|
            key_id = request.matched_route.params["key_id"].to_i64? || raise Hotdish::VMs::ValidationError.new("#{request.matched_route.params["key_id"]} isn't an SSH key id")
            key = Hotdish::SSHKeys.find?(key_id)
            label = key.try(&.name) || "the key"
            if push
              Hotdish::VMs::Service.push_ssh_key(vm, key_id, actor(context))
              redirect_with(context, back_path(vm), "success", "Added #{label} to the authorized keys on #{vm.name}.")
            else
              Hotdish::VMs::Service.revoke_ssh_key(vm, key_id, actor(context))
              redirect_with(context, back_path(vm), "success", "Removed #{label} from the authorized keys on #{vm.name}.")
            end
          end
        end

        def password_page(vm : Hotdish::VMs::VM, password : String, creating : Bool, ssh_password : Bool) : String
          title = "Password for #{vm.name}"
          nav = "vms"
          current = Hotdish::VMs::Repo.find?(vm.id) || vm
          username = current.username.presence || "the VM's user"
          response.headers["Cache-Control"] = "no-store"
          context.page.scripts = "js/vms.js"
          application_layout = Presenters::ApplicationLayout.load(context)
          render "vms/password.ecr"
        end

        def reset_password : String
          with_vm do |vm|
            choice = Params.password_choice(Params.from_form(RequestData.form(context)))
            Hotdish::VMs::Service.reset_password(vm, choice.password, choice.password_hash, actor(context), !choice.generated.nil?)
            if generated = choice.generated
              next password_page(vm, generated, false, Hotdish::VMs::Passwords.state(vm.id).ssh)
            end
            redirect_with(context, Presenters::VMPresenter.settings_path(vm.name, "access", "password"), "success", "Changed the password on #{vm.name}.")
          end
        end

        def remove_password : String
          with_vm do |vm|
            Hotdish::VMs::Service.remove_password(vm, actor(context))
            redirect_with(context, Presenters::VMPresenter.settings_path(vm.name, "access", "password"), "success", "Removed the password on #{vm.name}. SSH keys are the only way in now.")
          end
        end

        def delete : String
          with_vm do |vm|
            job_id = Hotdish::VMs::Service.delete(vm, Params.confirm_name(Params.from_form(RequestData.form(context))), actor(context))
            redirect_with(context, "/jobs/#{job_id}", "success", "Deleting #{vm.name}.")
          end
        end

        def reinstall : String
          with_vm do |vm|
            fields = Params.from_form(RequestData.form(context))
            Hotdish::VMs::Service.reinstall(vm, Params.reinstall(fields), Params.confirm_name(fields), actor(context))
            redirect_with(context, Presenters::VMPresenter.path(vm.name), "success", "Reinstalling #{vm.name}.")
          end
        end

        def move_page : String
          name = request.matched_route.params["name"]
          vm = Hotdish::VMs::Repo.find_by_name?(name)
          return vm_not_found(name) unless vm
          title = "Move #{vm.name}"
          nav = "vms"
          source_name = Hotdish::VMs::Move.host_name(vm.host_id) || "unknown"
          destinations = Hotdish::VMs::Move.destinations(vm)
          plan = nil
          check_error = nil
          selected_id = request.query_params["to"]?.try(&.to_i64?)
          if host_id = selected_id
            begin
              plan = Hotdish::VMs::Move.check(vm, host_id, request.query_params["address"]?.presence)
            rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
              check_error = Presenters::VMPresenter.sentence(error.message)
            end
          end
          context.page.scripts = "js/vms.js"
          move = Presenters::VMMove.new(destinations, plan)
          application_layout = Presenters::ApplicationLayout.load(context)
          render "vms/move.ecr"
        end

        def move : String
          with_vm do |vm|
            fields = Params.from_form(RequestData.form(context))
            host_id = Params.existing_host_id(fields)
            force_off = Params.bool(Params.text(fields, "force_off"), false)
            by_hand = Params.bool(Params.text(fields, "network_by_hand"), false)
            job_id = Hotdish::VMs::Move.start(vm, host_id, Params.text(fields, "address"), force_off, Params.confirm_name(fields), actor(context), by_hand)
            redirect_with(context, "/jobs/#{job_id}", "success", "Moving #{vm.name}. It stays off until it starts on the new host.")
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
          {
            config:  config,
            pending: {changes: pending.changes, checked_at: pending.checked_at},
            restart: Hotdish::VMs::Restarts.find?(vm.id),
            dns:     {override: dns, servers: Hotdish::VMs::VmDns.effective(addresses, dns)},
          }
        end

        def change_config : String
          with_vm do |vm|
            fields = Params.from_form(RequestData.form(context))
            result = Hotdish::VMs::Service.change_config(vm, Params.text(fields, "cpu_mode"), Params.flag(fields, "watchdog"), Params.flag(fields, "autostart"), actor(context), Params.flag(fields, "return_memory"))
            message = result.pending.waiting? ? "Saved. The changes wait for #{vm.name} to restart. The top of the page lists what's waiting." : "Saved."
            message = ([message] + result.notes.map { |note| Presenters::VMPresenter.sentence(note) }).join(" ")
            redirect_with(context, Presenters::VMPresenter.settings_path(vm.name, "setup", "vm-config"), result.notes.empty? ? "success" : "warning", message)
          end
        end

        def set_dns : String
          with_vm do |vm|
            fields = Params.from_form(RequestData.form(context))
            entries = Params.bool(Params.text(fields, "use_range"), false) ? [] of String : Params.words(fields, "dns")
            job_id = Hotdish::VMs::Service.set_dns(vm, entries, actor(context))
            redirect_with(context, "/jobs/#{job_id}", "success", "Changing the DNS servers on #{vm.name}.")
          end
        end

        def restart_now : String
          with_vm do |vm|
            job_id = Hotdish::VMs::Service.restart(vm, actor(context))
            redirect_with(context, "/jobs/#{job_id}", "success", "Restarting #{vm.name}.")
          end
        end

        def schedule_restart : String
          with_vm do |vm|
            at = Presenters::VMPresenter.parse_datetime(Params.text(Params.from_form(RequestData.form(context)), "at"))
            scheduled = Hotdish::VMs::Restarts.schedule(vm, at, actor(context))
            redirect_with(context, back_path(vm), "success", "Scheduled a restart of #{vm.name} for #{timestamp(scheduled.run_at)}.")
          end
        end

        def cancel_restart : String
          with_vm do |vm|
            Hotdish::VMs::Restarts.cancel(vm, actor(context))
            redirect_with(context, back_path(vm), "success", "Cancelled the scheduled restart of #{vm.name}.")
          end
        end

        def cleanup : String
          with_vm do |vm|
            job_id = Hotdish::VMs::Service.cleanup(vm, Params.confirm_name(Params.from_form(RequestData.form(context))), actor(context))
            redirect_with(context, "/jobs/#{job_id}", "success", "Cleaning up #{vm.name}.")
          end
        end
      end
    end
  end
end
