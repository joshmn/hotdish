require "./vm_resource_controller"
require "../controller"
require "json"
require "uri"
require "../helpers"
require "../presenters/params"
require "../presenters/records"
require "../presenters/vm_page"
require "../presenters/job_text"
require "../presenters/vm_presenter"
require "../presenters/vm_events"
require "../presenters/api"
require "../presenters/pages"
require "../presenters/delete_preview"
require "../presenters/setup_steps"
require "../presenters/vm_list"
require "../presenters/bulk_actions"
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
          get "/vms" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).index
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          get "/vms/new" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).new_vm
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          get "/vms/new/name" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).suggest_name
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/vms" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).create
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/vms/bulk" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).bulk
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/vms/bulk" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).api_bulk
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          get "/vms/:name" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).show
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          get "/vms/:name/settings/:section" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).show
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/vms/:name/start" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).start
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/vms/:name/stop" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).stop
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/vms/:name/force-off" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).force_off
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/vms/:name/reboot" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).reboot
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/vms/:name/protect" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).protect
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/vms/:name/notes" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).notes
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/vms/:name/resize" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).resize
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/vms/:name/ip" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).change_ip
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/vms/:name/ips" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).add_ip
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/vms/:name/ips/remove" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).remove_ip
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/vms/:name/run" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).run
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/vms/:name/run-scripts" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).run_scripts
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/vms/:name/integrations/:integration/install" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).install_integration
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/vms/:name/integrations/:integration/remove" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).remove_integration
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/vms/:name/firewalls" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).firewalls
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/vms/:name/firewalls/retry" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).retry_firewalls
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/vms/:name/ssh-keys/:key_id/push" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).push_ssh_key
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/vms/:name/ssh-keys/:key_id/revoke" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).revoke_ssh_key
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/vms/:name/password" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).reset_password
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/vms/:name/password/remove" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).remove_password
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/vms/:name/delete" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).delete
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/vms/:name/cleanup" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).cleanup
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/vms/:name/reinstall" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).reinstall
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          get "/vms/:name/move" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).move_page
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/vms/:name/move" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).move
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          get "/api/v1/vms/:name/move" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).api_move_destinations
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          get "/api/v1/vms/:name/move/check" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).api_check_move
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/vms/:name/move" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).api_move
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/vms/:name/config" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).change_config
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/vms/:name/dns" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).set_dns
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/vms/:name/restart" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).restart_now
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/vms/:name/restart/schedule" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).schedule_restart
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/vms/:name/restart/cancel" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).cancel_restart
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          get "/api/v1/vms/:name/events" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).api_events
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          get "/api/v1/vms/:name/config" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).api_config
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/vms/:name/config" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).api_change_config
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/vms/:name/dns" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).api_dns
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/vms/:name/restart" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).api_restart
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/vms/:name/restart/cancel" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).api_restart_cancel
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/vms/:name/features" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).enable_features
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/vms/:name/limits" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).set_limits
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          get "/api/v1/vms" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).api_index
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          get "/api/v1/os" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).api_os
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          get "/api/v1/vms/placement" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).api_placement
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          get "/api/v1/vms/:name" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).api_show
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/vms" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).api_create
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/vms/:name/start" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).api_start
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/vms/:name/stop" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).api_stop
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/vms/:name/force-off" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).api_force_off
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/vms/:name/reboot" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).api_reboot
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/vms/:name/resize" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).api_resize
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/vms/:name/ip" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).api_change_ip
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/vms/:name/ips" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).api_add_ip
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/vms/:name/ips/remove" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).api_remove_ip
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/vms/:name/exec" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).api_exec
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          get "/api/v1/vms/:name/integrations" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).api_integrations
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/vms/:name/integrations/:integration/install" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).api_install_integration
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/vms/:name/integrations/:integration/remove" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).api_remove_integration
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/vms/:name/run-scripts" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).api_run_scripts
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          get "/api/v1/vms/:name/delete-preview" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).api_delete_preview
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/vms/:name/delete" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).api_delete
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/vms/:name/cleanup" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).api_cleanup
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/vms/:name/reinstall" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).api_reinstall
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          get "/api/v1/vms/:name/limits" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).api_limits
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/vms/:name/limits" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).api_set_limits
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          get "/api/v1/vms/:name/features" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).api_features
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/vms/:name/features" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).api_enable_features
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/vms/:name/protect" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).api_protect
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/vms/:name/notes" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).api_notes
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          get "/api/v1/vms/:name/firewalls" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).api_firewalls
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/vms/:name/firewalls" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).api_assign_firewalls
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/vms/:name/ssh-keys/:key_id/push" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).api_push_ssh_key
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/vms/:name/ssh-keys/:key_id/revoke" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).api_revoke_ssh_key
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/vms/:name/password" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).api_reset_password
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/vms/:name/password/remove" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).api_remove_password
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
        end

        def self.page_routes : Nil
          get "/vms/:name/:tab" do |env|
            Hotdish::Web::Controllers::VMsController.new(env).show
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
        end

        def new_vm : String
          wanted = request.query_params["host"]?.try(&.strip).presence
          host_id = wanted.try { |value| VMPresenter.host_rows.find { |row| row.id.to_s == value || row.name == value }.try(&.id) }
          new_page(CreateForm.defaults.copy_with(name: Hotdish::VMs::NameIdeas.suggest, host_id: host_id))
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
            from, to = VmEvents.window(request.query_params["from"]?, request.query_params["to"]?)
            {events: VmEvents.for(vm, from, to)}.to_json
          rescue error : VmEvents::SpanError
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
          Api.call(context) { {vms: VMPresenter.rows(Hotdish::VMs::Repo.all).map { |row| VMPresenter.json(row) }}.to_json }
        end

        def api_os : String
          Api.call(context) { {os: VMPresenter.os_json}.to_json }
        end

        def api_placement : String
          Api.call(context) do
            response.headers["Cache-Control"] = "no-store"
            fields = Params.from_form(request.query_params)
            PlacementPresenter.from_fields(fields, VMPresenter.host_rows).to_json
          end
        end

        def api_show : String
          Api.vm(context) { |vm| {vm: VMPresenter.current_json(vm)}.to_json }
        end

        def api_create : String
          Api.call(context) do
            fields = Params.from_request(context)
            choice = Params.password_choice(fields)
            vm, job_id = Hotdish::VMs::Service.create(Params.create(fields, choice), actor(context))
            response.status_code = 201
            if generated = choice.generated
              response.headers["Cache-Control"] = "no-store"
              {job_id: job_id, vm: VMPresenter.current_json(vm), password: generated}.to_json
            else
              {job_id: job_id, vm: VMPresenter.current_json(vm)}.to_json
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
            {ok: true, job_id: job_id, vm: VMPresenter.current_json(vm)}.to_json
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
            {integrations: Hotdish::GuestIntegrations.rows(vm).map { |row| VMPresenter.integration_json(row) }}.to_json
          end
        end

        def api_install_integration : String
          Api.vm(context) do |vm|
            job_id = Hotdish::VMs::Service.install_integration(vm, context.params.url["integration"], actor(context))
            response.status_code = 202
            {job_id: job_id}.to_json
          end
        end

        def api_remove_integration : String
          Api.vm(context) do |vm|
            job_id = Hotdish::VMs::Service.remove_integration(vm, context.params.url["integration"], actor(context))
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
            Hotdish::Web::DeletePreview.build(vm, host_name).to_json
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
            {ok: true, vm: VMPresenter.current_json(vm)}.to_json
          end
        end

        def api_notes : String
          Api.vm(context) do |vm|
            value = Params.from_request(context)["notes"]?
            Hotdish::VMs::Service.update_notes(vm, value.is_a?(String) ? value : "", actor(context))
            {ok: true, vm: VMPresenter.current_json(vm)}.to_json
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
            {ok: true, vm: VMPresenter.current_json(vm)}.to_json
          end
        end

        def api_ssh_key(push : Bool) : String
          Api.vm(context) do |vm|
            key_id = context.params.url["key_id"].to_i64? || raise Hotdish::VMs::ValidationError.new("#{context.params.url["key_id"]} isn't an SSH key id")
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
          hosts = VMPresenter.host_rows
          list = VmList::Params.from(request.query_params)
          os_labels = VMPresenter.os_labels
          now = Time.utc.to_unix
          all_rows = VMPresenter.rows(Hotdish::VMs::Repo.all)
          systems = VmList.systems(all_rows, os_labels)
          systems << list.system unless list.system.empty? || systems.includes?(list.system)
          counts = {
            "all"       => all_rows.size,
            "running"   => all_rows.count { |row| row.state == "running" },
            "stopped"   => all_rows.count { |row| row.state == "shut_off" },
            "attention" => all_rows.count(&.needs_attention?),
          }
          rows = VmList.sort(VmList.filter(all_rows, list, os_labels, now), list)
          filtered = list.filtered?
          since = Hotdish::VMs::Repo.state_changed_all
          failed_times = VmList.failed_at(rows.select(&.backup_failed).map(&.vm.id))
          step_notes = rows.select { |row| row.state == "provisioning" }.to_h { |row| {row.vm.id, SetupSteps.progress_for(row.vm, VmList.os_label(row, os_labels))} }
          left_alone = Hotdish::VMs::Import.ignored
          skipped = left_alone.map(&.uuid).to_set
          outside = hosts.flat_map do |host|
            report = Hotdish::VMs::Drift.last_report(host.id).try(&.[0])
            domains = report ? report.unknown_domains.reject { |domain| skipped.includes?(domain.uuid) } : [] of Hotdish::HostTypes::DomainInfo
            domains.map { |domain| {host, domain} }
          end
          host_names = hosts.to_h { |host| {host.id, host.name} }
          context.set "scripts", "js/vms.js js/vm_list.js"
          env = context
          render "src/views/vms/index.ecr", "src/views/layout.ecr"
        end

        def bulk : String
          fields = Params.from_form(context.params.body)
          back = VmList::Params.from(context.params.body).path
          begin
            outcome = BulkActions.run(Params.text(fields, "action") || "", Params.list(fields, "vm_names") || [] of String, actor(context))
            redirect_with(context, back, outcome.flash_kind, outcome.flash_text)
          rescue error : Hotdish::VMs::ValidationError
            redirect_with(context, back, "danger", VMPresenter.sentence(error.message))
          end
        end

        def api_bulk : String
          Api.call(context) do
            fields = Params.from_request(context)
            BulkActions.run(Params.text(fields, "action") || "", Params.list(fields, "vm_names") || [] of String, actor(context)).to_json
          end
        end

        def new_page(form : CreateForm = CreateForm.defaults, errors : Array(String) = [] of String) : String
          title = "New VM"
          nav = "vms"
          hosts = VMPresenter.host_rows
          open_ids = hosts.select(&.accepts_new_vms).map(&.id).to_set
          images = Hotdish::VMs::Images.enabled
          saved_scripts = Hotdish::VMs::Scripts.all.reject(&.builtin?)
          firewalls = Hotdish::Firewalls::Repo.all
          keys = Hotdish::SSHKeys.all
          free_addresses, ip_truncated = VMPresenter.free_addresses(nil)
          free_addresses = free_addresses.select { |free| open_ids.includes?(free.host_id) }
          private_choices = VMPresenter.private_choices.select { |choice| open_ids.includes?(choice.host_id) }
          placement = PlacementPresenter.for_form(form, hosts)
          context.set "scripts", "js/vms.js js/new_vm.js"
          env = context
          render "src/views/vms/new.ecr", "src/views/layout.ecr"
        end

        def create : String
          fields = Params.from_form(context.params.body)
          begin
            choice = Params.password_choice(fields)
            params = Params.create(fields, choice)
            vm, _job_id = Hotdish::VMs::Service.create(params, actor(context))
            if generated = choice.generated
              flash(context, "success", "Creating #{vm.name}.")
              return password_page(vm, generated, true, params.ssh_password)
            end
            redirect_with(context, VMPresenter.path(vm.name), "success", "Creating #{vm.name}.")
          rescue error : Hotdish::VMs::CapacityError
            response.status_code = 409
            new_page(CreateForm.from_fields(fields), error.reasons.map { |reason| VMPresenter.sentence(reason) })
          rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
            Log.warn { "couldn't create a VM: #{error.message}" }
            response.status_code = Api.status_for(error)
            new_page(CreateForm.from_fields(fields), [VMPresenter.sentence(error.message)])
          end
        end

        def show(error : String? = nil, agent_dead : Bool = false, forced_tab : String? = nil) : String
          name = context.params.url["name"]
          vm = Hotdish::VMs::Repo.find_by_name?(name)
          return vm_not_found(name) unless vm
          section = context.params.url["section"]?
          tab = section ? "settings" : context.params.url["tab"]?
          unless forced_tab
            if target = VMPresenter.redirect_for(vm.name, tab, section, context.request.query_params)
              Web.redirect(context, target, 301)
              return ""
            end
            unless VMPresenter.page_exists?(tab, section)
              return Pages.not_found(context, "vms", "Page not found", "#{vm.name} doesn't have that page.", VMPresenter.path(vm.name), "Back to #{vm.name}")
            end
          end
          page = VMPresenter.page(vm, forced_tab || tab || "overview", request.query_params["range"]? || "", request.query_params["month"]?, request.query_params["from"]?, request.query_params["to"]?, section)
          page.error = error
          page.agent_dead = agent_dead
          title = vm.name
          nav = "vms"
          context.set "scripts", "vendor/uplot/uPlot.iife.min.js js/charts.js js/vms.js js/system.js"
          context.set "scripts", "#{(context.get?("scripts").try(&.as?(String)) || "")} js/setup_steps.js" if vm.provisioning? && page.active_job
          context.set "styles", "vendor/uplot/uPlot.min.css"
          env = context
          render "src/views/vms/show.ecr", "src/views/layout.ecr"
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
            fields = Params.from_form(context.params.body)
            on = Params.bool(Params.text(fields, "protected"), true)
            Hotdish::VMs::Service.set_protected(vm, on, Params.text(fields, "confirm_name"), actor(context))
            redirect_with(context, back_path(vm), "success", on ? "#{vm.name} is protected. Stop, force off, reinstall, delete, restore in place and snapshot roll-back are blocked until you turn protection off." : "Protection is off on #{vm.name}. Everything protection blocked works on it again.")
          end
        end

        def notes : String
          with_vm do |vm|
            Hotdish::VMs::Service.update_notes(vm, context.params.body["notes"]? || "", actor(context))
            redirect_with(context, back_path(vm), "success", "Saved the notes for #{vm.name}.")
          end
        end

        def resize : String
          with_vm do |vm|
            change = Params.resize(Params.from_form(context.params.body))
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
            fields = Params.from_form(context.params.body)
            job_id = Hotdish::VMs::Service.change_ip(vm, Params.address(fields), actor(context), Params.family(fields))
            redirect_with(context, VMPresenter.path(vm.name), "success", "Changing the address of #{vm.name} (job #{job_id}).")
          rescue error : Hotdish::VMs::AgentDeadError
            response.status_code = 409
            show(VMPresenter.sentence(error.message), true, "network")
          end
        end

        def add_ip : String
          with_vm do |vm|
            fields = Params.from_form(context.params.body)
            job_id = Hotdish::VMs::Service.add_ip(vm, Params.address(fields), actor(context), Params.family(fields))
            redirect_with(context, "/jobs/#{job_id}", "success", "Adding another address to #{vm.name}.")
          end
        end

        def remove_ip : String
          with_vm do |vm|
            address = Params.text(Params.from_form(context.params.body), "address") || raise Hotdish::VMs::ValidationError.new("say which address to remove")
            job_id = Hotdish::VMs::Service.remove_ip(vm, address, actor(context))
            redirect_with(context, "/jobs/#{job_id}", "success", "Removing #{address} from #{vm.name}.")
          end
        end

        def run : String
          with_vm do |vm|
            command = Params.command(Params.from_form(context.params.body))
            result = Hotdish::VMs::Service.run_command(vm, command, actor(context))
            redirect_with(context, VMPresenter.settings_path(vm.name, "setup", "run-command"), result.success? ? "success" : "warning", VMPresenter.run_summary(result))
          end
        end

        def run_scripts : String
          with_vm do |vm|
            job_id = Hotdish::VMs::Service.run_scripts(vm, Params.script_ids(Params.from_form(context.params.body)), actor(context))
            redirect_with(context, "/jobs/#{job_id}", "success", "Running scripts on #{vm.name}.")
          end
        end

        def integration(install : Bool) : String
          with_vm do |vm|
            id = context.params.url["integration"]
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
            ids = Params.firewall_ids(Params.from_form(context.params.body))
            job_id = Hotdish::Firewalls::Service.assign(vm, ids, actor(context))
            message = ids.empty? ? "Taking the firewall off #{vm.name} (job #{job_id})." : "Updating the firewall on #{vm.name} (job #{job_id})."
            redirect_with(context, VMPresenter.path(vm.name, "/network#firewall"), "success", message)
          end
        end

        def retry_firewalls : String
          with_vm do |vm|
            job_id = Hotdish::Firewalls::Service.retry(vm, actor(context))
            redirect_with(context, VMPresenter.path(vm.name, "/network#firewall"), "success", "Retrying the firewall on #{vm.name} (job #{job_id}).")
          end
        end

        def ssh_key(push : Bool) : String
          with_vm do |vm|
            key_id = context.params.url["key_id"].to_i64? || raise Hotdish::VMs::ValidationError.new("#{context.params.url["key_id"]} isn't an SSH key id")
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
          context.set "scripts", "js/vms.js"
          env = context
          render "src/views/vms/password.ecr", "src/views/layout.ecr"
        end

        def reset_password : String
          with_vm do |vm|
            choice = Params.password_choice(Params.from_form(context.params.body))
            Hotdish::VMs::Service.reset_password(vm, choice.password, choice.password_hash, actor(context), !choice.generated.nil?)
            if generated = choice.generated
              next password_page(vm, generated, false, Hotdish::VMs::Passwords.state(vm.id).ssh)
            end
            redirect_with(context, VMPresenter.settings_path(vm.name, "access", "password"), "success", "Changed the password on #{vm.name}.")
          end
        end

        def remove_password : String
          with_vm do |vm|
            Hotdish::VMs::Service.remove_password(vm, actor(context))
            redirect_with(context, VMPresenter.settings_path(vm.name, "access", "password"), "success", "Removed the password on #{vm.name}. SSH keys are the only way in now.")
          end
        end

        def delete : String
          with_vm do |vm|
            job_id = Hotdish::VMs::Service.delete(vm, Params.confirm_name(Params.from_form(context.params.body)), actor(context))
            redirect_with(context, "/jobs/#{job_id}", "success", "Deleting #{vm.name}.")
          end
        end

        def reinstall : String
          with_vm do |vm|
            fields = Params.from_form(context.params.body)
            Hotdish::VMs::Service.reinstall(vm, Params.reinstall(fields), Params.confirm_name(fields), actor(context))
            redirect_with(context, VMPresenter.path(vm.name), "success", "Reinstalling #{vm.name}.")
          end
        end

        def move_page : String
          name = context.params.url["name"]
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
              check_error = VMPresenter.sentence(error.message)
            end
          end
          context.set "scripts", "js/vms.js"
          env = context
          render "src/views/vms/move.ecr", "src/views/layout.ecr"
        end

        def move : String
          with_vm do |vm|
            fields = Params.from_form(context.params.body)
            host_id = Params.existing_host_id(fields)
            force_off = Params.bool(Params.text(fields, "force_off"), false)
            by_hand = Params.bool(Params.text(fields, "network_by_hand"), false)
            job_id = Hotdish::VMs::Move.start(vm, host_id, Params.text(fields, "address"), force_off, Params.confirm_name(fields), actor(context), by_hand)
            redirect_with(context, "/jobs/#{job_id}", "success", "Moving #{vm.name}. It stays off until it starts on the new host.")
          end
        end

        def set_limits : String
          with_vm do |vm|
            limits = Params.limits(Params.from_form(context.params.body), Hotdish::VMs::Service.limits(vm))
            Hotdish::VMs::Service.set_limits(vm, limits, actor(context))
            message = limits.none? ? "#{vm.name} has no speed limits now." : "Saved. Speed limits are in effect on #{vm.name}."
            redirect_with(context, VMPresenter.settings_path(vm.name, "resources", "speed-limits"), "success", message)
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
            redirect_with(context, VMPresenter.settings_path(vm.name, "setup", "vm-setup"), "success", message)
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
            fields = Params.from_form(context.params.body)
            result = Hotdish::VMs::Service.change_config(vm, Params.text(fields, "cpu_mode"), Params.flag(fields, "watchdog"), Params.flag(fields, "autostart"), actor(context), Params.flag(fields, "return_memory"))
            message = result.pending.waiting? ? "Saved. The changes wait for #{vm.name} to restart. The top of the page lists what's waiting." : "Saved."
            message = ([message] + result.notes.map { |note| VMPresenter.sentence(note) }).join(" ")
            redirect_with(context, VMPresenter.settings_path(vm.name, "setup", "vm-config"), result.notes.empty? ? "success" : "warning", message)
          end
        end

        def set_dns : String
          with_vm do |vm|
            fields = Params.from_form(context.params.body)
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
            at = VMPresenter.parse_datetime(Params.text(Params.from_form(context.params.body), "at"))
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
            job_id = Hotdish::VMs::Service.cleanup(vm, Params.confirm_name(Params.from_form(context.params.body)), actor(context))
            redirect_with(context, "/jobs/#{job_id}", "success", "Cleaning up #{vm.name}.")
          end
        end
      end
    end
  end
end
