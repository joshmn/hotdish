require "./vm_resource_controller"
require "../../vms/service/guest"
require "../../vms/service/password"

module Hotdish
  module Web
    module Controllers
      class VMAccessController < VMResourceController
        def self.routes : Nil
          Amber::Server.router.draw :web do
            route :post, "/vms/:name/ssh-keys/:key_id/push", Hotdish::Web::Controllers::VMAccessController, :push_ssh_key
            route :post, "/vms/:name/ssh-keys/:key_id/revoke", Hotdish::Web::Controllers::VMAccessController, :revoke_ssh_key
            route :post, "/vms/:name/password", Hotdish::Web::Controllers::VMAccessController, :reset_password
            route :post, "/vms/:name/password/remove", Hotdish::Web::Controllers::VMAccessController, :remove_password
            route :post, "/api/v1/vms/:name/ssh-keys/:key_id/push", Hotdish::Web::Controllers::VMAccessController, :api_push_ssh_key
            route :post, "/api/v1/vms/:name/ssh-keys/:key_id/revoke", Hotdish::Web::Controllers::VMAccessController, :api_revoke_ssh_key
            route :post, "/api/v1/vms/:name/password", Hotdish::Web::Controllers::VMAccessController, :api_reset_password
            route :post, "/api/v1/vms/:name/password/remove", Hotdish::Web::Controllers::VMAccessController, :api_remove_password
          end
        end

        def push_ssh_key : String
          ssh_key(true)
        end

        def revoke_ssh_key : String
          ssh_key(false)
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
      end
    end
  end
end
