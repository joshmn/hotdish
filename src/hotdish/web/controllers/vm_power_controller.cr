require "./vm_resource_controller"
require "../../vms/restarts"

module Hotdish
  module Web
    module Controllers
      class VMPowerController < VMResourceController
        def self.routes : Nil
          Amber::Server.router.draw :web do
            route :post, "/vms/:name/start", Hotdish::Web::Controllers::VMPowerController, :start
            route :post, "/vms/:name/stop", Hotdish::Web::Controllers::VMPowerController, :stop
            route :post, "/vms/:name/force-off", Hotdish::Web::Controllers::VMPowerController, :force_off
            route :post, "/vms/:name/reboot", Hotdish::Web::Controllers::VMPowerController, :reboot
            route :post, "/vms/:name/restart", Hotdish::Web::Controllers::VMPowerController, :restart_now
            route :post, "/vms/:name/restart/schedule", Hotdish::Web::Controllers::VMPowerController, :schedule_restart
            route :post, "/vms/:name/restart/cancel", Hotdish::Web::Controllers::VMPowerController, :cancel_restart
            route :post, "/api/v1/vms/:name/restart", Hotdish::Web::Controllers::VMPowerController, :api_restart
            route :post, "/api/v1/vms/:name/restart/cancel", Hotdish::Web::Controllers::VMPowerController, :api_restart_cancel
            route :post, "/api/v1/vms/:name/start", Hotdish::Web::Controllers::VMPowerController, :api_start
            route :post, "/api/v1/vms/:name/stop", Hotdish::Web::Controllers::VMPowerController, :api_stop
            route :post, "/api/v1/vms/:name/force-off", Hotdish::Web::Controllers::VMPowerController, :api_force_off
            route :post, "/api/v1/vms/:name/reboot", Hotdish::Web::Controllers::VMPowerController, :api_reboot
          end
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

        def api_power(action : String) : String
          Api.vm(context) do |vm|
            run_power(vm, action)
            {ok: true, vm: Presenters::VMPresenter.current_json(vm)}.to_json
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
      end
    end
  end
end
