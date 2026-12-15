require "./host_resource_controller"
require "../../vms/ip_pool"

module Hotdish
  module Web
    module Controllers
      class HostNetworkingController < HostResourceController
        def self.routes : Nil
          Amber::Server.router.draw :web do
            route :post, "/hosts/:id/ips", HostNetworkingController, :add_ips
            route :post, "/hosts/:id/ips/:address_id/remove", HostNetworkingController, :remove_ip
            route :post, "/api/v1/hosts/:id/ips", HostNetworkingController, :api_add_ips
            route :post, "/api/v1/hosts/:id/ips/:address_id/remove", HostNetworkingController, :api_remove_ip
          end
        end

        def api_add_ips : String
          Api.call(context) do
            row = find_api() || raise Hotdish::VMs::NotFoundError.new("that host doesn't exist")
            before = Hotdish::VMs::IpPool.free_count(row.id)
            subnet_id = self.class.create_pool(row.id, Params.from_request(context), actor(context))
            context.response.status_code = 201
            {subnet_id: subnet_id, added: Hotdish::VMs::IpPool.free_count(row.id) - before}.to_json
          end
        end

        def api_remove_ip : String
          Api.call(context) do
            row = find_api() || raise Hotdish::VMs::NotFoundError.new("that host doesn't exist")
            Hotdish::VMs::IpPool.remove_address(row.id, row.name, request.matched_route.params["address_id"]?.try(&.to_i64?), actor(context))
            {ok: true}.to_json
          end
        end

        def self.create_pool(host_id : Int64, fields : Params::Fields, actor : Hotdish::Audit::Actor) : Int64
          Hotdish::VMs::IpPool.add_addresses(
            host_id,
            Params.text(fields, "addresses") || "",
            Params.text(fields, "gateway") || "",
            Params.words(fields, "dns"),
            Forms::HostIpForm.provider_macs(fields),
            actor,
            Hotdish::VMs::IpPool.parse_vlan(Params.text(fields, "vlan"))
          )
        end

        def add_ips : String
          row = find()
          return redirect_with(context, "/hosts", "error", "That host doesn't exist.") unless row
          fields = Params.from_form(RequestData.form(context))
          begin
            before = Hotdish::VMs::IpPool.free_count(row.id)
            self.class.create_pool(row.id, fields, actor(context))
            added = Hotdish::VMs::IpPool.free_count(row.id) - before
            redirect_with(context, Presenters::HostPresenter.path(row.id, "ips"), "success", "Added #{added} #{added == 1 ? "address" : "addresses"} to #{row.name}'s IP pool.")
          rescue error : Hotdish::VMs::Error
            redirect_with(context, "/system/network?host=#{row.id}", "error", Presenters::VMPresenter.sentence(error.message))
          end
        end

        def remove_ip : String
          row = find()
          return redirect_with(context, "/hosts", "error", "That host doesn't exist.") unless row
          back = Params.text(Params.from_form(RequestData.form(context)), "back")
          back = Presenters::HostPresenter.path(row.id, "ips") unless back && back.starts_with?("/system/network")
          begin
            Hotdish::VMs::IpPool.remove_address(row.id, row.name, request.matched_route.params["address_id"]?.try(&.to_i64?), actor(context))
            redirect_with(context, back, "success", "Removed the address from #{row.name}'s IP pool.")
          rescue error : Hotdish::VMs::Error
            redirect_with(context, back, "error", Presenters::VMPresenter.sentence(error.message))
          end
        end
      end
    end
  end
end
