require "./vm_resource_controller"
require "../../vms/service/guest"
require "../../vms/service/config"
require "../../vms/service/take_network"
require "../../firewalls"

module Hotdish
  module Web
    module Controllers
      class VMNetworkingController < VMResourceController
        def self.routes : Nil
          Amber::Server.router.draw :web do
            route :post, "/vms/:name/ip", Hotdish::Web::Controllers::VMNetworkingController, :change_ip
            route :post, "/vms/:name/ips", Hotdish::Web::Controllers::VMNetworkingController, :add_ip
            route :post, "/vms/:name/ips/remove", Hotdish::Web::Controllers::VMNetworkingController, :remove_ip
            route :post, "/vms/:name/firewalls", Hotdish::Web::Controllers::VMNetworkingController, :firewalls
            route :post, "/vms/:name/firewalls/retry", Hotdish::Web::Controllers::VMNetworkingController, :retry_firewalls
            route :post, "/vms/:name/network/take", Hotdish::Web::Controllers::VMNetworkingController, :take_network
            route :post, "/vms/:name/dns", Hotdish::Web::Controllers::VMNetworkingController, :set_dns
            route :post, "/api/v1/vms/:name/dns", Hotdish::Web::Controllers::VMNetworkingController, :api_dns
            route :post, "/api/v1/vms/:name/ip", Hotdish::Web::Controllers::VMNetworkingController, :api_change_ip
            route :post, "/api/v1/vms/:name/ips", Hotdish::Web::Controllers::VMNetworkingController, :api_add_ip
            route :post, "/api/v1/vms/:name/ips/remove", Hotdish::Web::Controllers::VMNetworkingController, :api_remove_ip
            route :get, "/api/v1/vms/:name/firewalls", Hotdish::Web::Controllers::VMNetworkingController, :api_firewalls
            route :head, "/api/v1/vms/:name/firewalls", Hotdish::Web::Controllers::VMNetworkingController, :api_firewalls
            route :post, "/api/v1/vms/:name/firewalls", Hotdish::Web::Controllers::VMNetworkingController, :api_assign_firewalls
          end
        end

        def api_dns : String
          Api.vm(context) do |vm|
            fields = Params.from_request(context)
            job_id = Hotdish::VMs::Service.set_dns(vm, Params.words(fields, "dns"), actor(context))
            {ok: true, job_id: job_id}.to_json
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

        def firewalls_json(vm : Hotdish::VMs::VM) : NamedTuple
          status, error = Hotdish::Firewalls::Service.status(vm.id)
          {
            firewalls: Hotdish::Firewalls::Repo.for_vm(vm.id).map { |firewall| {id: firewall.id, name: firewall.name} },
            status:    status.to_s.downcase,
            error:     error,
            rules:     Hotdish::Firewalls::Repo.desired(vm.id),
          }
        end

        def change_ip : String
          with_vm do |vm|
            fields = Params.from_form(RequestData.form(context))
            job_id = Hotdish::VMs::Service.change_ip(vm, Params.address(fields), actor(context), Params.family(fields))
            redirect_with(context, Presenters::VMPresenter.path(vm.name), "success", "Changing the address of #{vm.name} (job #{job_id}).")
          rescue error : Hotdish::VMs::AgentDeadError
            response.status_code = 409
            vm_page(Presenters::VMPresenter.sentence(error.message), true, "network")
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

        def take_network : String
          with_vm do |vm|
            job_id = Hotdish::VMs::Service.take_network(vm, actor(context))
            redirect_with(context, "/jobs/#{job_id}", "success", "Taking over #{vm.name}'s network settings.")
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
      end
    end
  end
end
