require "../controller"
require "json"
require "../helpers"
require "../presenters/params"
require "../presenters/vm_presenter"
require "../presenters/network_presenter"
require "../presenters/host_presenter"
require "../presenters/api"
require "../../vms/ip_pool"

module Hotdish
  module Web
    module Controllers
      class NetworkController < Controller
        Log = ::Log.for("web.network")

        def self.routes : Nil
          get "/system/network" do |env|
            Hotdish::Web::Controllers::NetworkController.new(env).page
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/system/network/subnets" do |env|
            Hotdish::Web::Controllers::NetworkController.new(env).add
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/system/network/subnets/:id/remove" do |env|
            Hotdish::Web::Controllers::NetworkController.new(env).remove
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/system/network/addresses" do |env|
            Hotdish::Web::Controllers::NetworkController.new(env).add_addresses
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/system/network/ipv6" do |env|
            Hotdish::Web::Controllers::NetworkController.new(env).add_ipv6
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/ipv6-blocks" do |env|
            Hotdish::Web::Controllers::NetworkController.new(env).api_add_ipv6
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          get "/api/v1/ips" do |env|
            Hotdish::Web::Controllers::NetworkController.new(env).api_show_ips
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/subnets" do |env|
            Hotdish::Web::Controllers::NetworkController.new(env).api_add_subnet
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/subnets/:id/remove" do |env|
            Hotdish::Web::Controllers::NetworkController.new(env).api_remove_subnet
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
        end

        def api_add_ipv6 : String
          Api.call(context) do
            subnet_id = add_ipv6_block(Params.from_request(context), actor(context))
            response.status_code = 201
            {subnet_id: subnet_id}.to_json
          end
        end

        def api_show_ips : String
          Api.call(context) { api_ips() }
        end

        def api_add_subnet : String
          Api.call(context) do
            fields = Params.from_request(context)
            subnet_id = (Params.text(fields, "cidr") || "").includes?(':') ? add_ipv6_block(fields, actor(context)) : add_subnet(fields, actor(context))
            response.status_code = 201
            {subnet_id: subnet_id}.to_json
          end
        end

        def api_remove_subnet : String
          Api.call(context) do
            id = context.params.url["id"].to_i64? || raise Hotdish::VMs::ValidationError.new("that isn't a subnet ID")
            Hotdish::VMs::IpPool.remove_subnet(id, actor(context))
            {ok: true}.to_json
          end
        end

        def add_subnet(fields : Params::Fields, actor : Hotdish::Audit::Actor) : Int64
          host_id = Params.existing_host_id(fields)
          cidr = Params.text(fields, "cidr") || ""
          gateway = Params.text(fields, "gateway") || ""
          vlan = Hotdish::VMs::IpPool.parse_vlan(Params.text(fields, "vlan"))
          Hotdish::VMs::IpPool.add_subnet(host_id, cidr, gateway, Params.words(fields, "dns"), Params.words(fields, "excluded"), actor, vlan)
        end

        def add_ipv6_block(fields : Params::Fields, actor : Hotdish::Audit::Actor) : Int64
          host_id = Params.existing_host_id(fields)
          cidr = Params.text(fields, "cidr") || ""
          gateway = Params.text(fields, "gateway") || ""
          mode = Params.text(fields, "mode") || "routed"
          unless {"routed", "on_link"}.includes?(mode)
            raise Hotdish::VMs::ValidationError.new("mode must be routed or on_link")
          end
          vlan = Hotdish::VMs::IpPool.parse_vlan(Params.text(fields, "vlan"))
          Hotdish::VMs::IpPool.add_ipv6_block(host_id, cidr, gateway, Params.words(fields, "dns"), mode == "routed", actor, vlan, Params.words(fields, "excluded"))
        end

        def back_path(fields : Params::Fields) : String
          back = Params.text(fields, "back") || ""
          back.matches?(/\A\/hosts\/\d+\/ips(#ipv6)?\z/) ? back : "/system/network#ipv6"
        end

        def page(form : SubnetForm = SubnetForm.defaults, error : String? = nil, v6_form : Ipv6Form = Ipv6Form.defaults, v6_error : String? = nil, addr_form : HostIpForm = HostIpForm.defaults, addr_error : String? = nil, addr_host : Int64? = nil) : String
          title = "Network"
          nav = "network"
          networks = NetworkPresenter.networks
          vm_names = NetworkPresenter.vm_names
          hosts = networks.map(&.host)
          picked_host = addr_host || request.query_params["host"]?.try(&.to_i64?)
          picked_host = nil unless picked_host && hosts.any? { |host| host.id == picked_host }
          v6_blocks = NetworkPresenter.ipv6_rows(networks)
          v6_show_host = true
          v6_hosts = hosts
          v6_back = "/system/network#ipv6"
          v6_vm_names = vm_names
          env = context
          render "src/views/network/index.ecr", "src/views/layout.ecr"
        end

        def add_ipv6 : String
          fields = Params.from_form(context.params.body)
          back = back_path(fields)
          begin
            add_ipv6_block(fields, actor(context))
            redirect_with(context, back, "success", "Added the IPv6 block #{Params.text(fields, "cidr")}.")
          rescue error : Hotdish::VMs::Error
            Log.warn { "couldn't add an ipv6 block: #{error.message}" }
            if back.starts_with?("/hosts/")
              return redirect_with(context, back, "error", VMPresenter.sentence(error.message))
            end
            response.status_code = 422
            page(v6_form: Ipv6Form.from_fields(fields), v6_error: VMPresenter.sentence(error.message))
          end
        end

        def add_addresses : String
          fields = Params.from_form(context.params.body)
          host_id = Params.text(fields, "host_id").try(&.to_i64?)
          host = host_id ? VMPresenter.host_rows.find { |candidate| candidate.id == host_id } : nil
          begin
            raise Hotdish::VMs::ValidationError.new("pick a host for these addresses") unless host
            before = Hotdish::VMs::IpPool.free_count(host.id)
            Hotdish::VMs::IpPool.add_addresses(
              host.id,
              Params.text(fields, "addresses") || "",
              Params.text(fields, "gateway") || "",
              Params.words(fields, "dns"),
              HostPresenter.provider_macs(fields),
              actor(context),
              Hotdish::VMs::IpPool.parse_vlan(Params.text(fields, "vlan"))
            )
            added = Hotdish::VMs::IpPool.free_count(host.id) - before
            redirect_with(context, "/system/network", "success", "Added #{added} #{added == 1 ? "address" : "addresses"} to #{host.name}.")
          rescue error : Hotdish::VMs::Error
            Log.warn { "couldn't add addresses: #{error.message}" }
            response.status_code = 422
            page(addr_form: HostIpForm.from_fields(fields), addr_error: VMPresenter.sentence(error.message), addr_host: host_id)
          end
        end

        def add : String
          fields = Params.from_form(context.params.body)
          begin
            add_subnet(fields, actor(context))
            redirect_with(context, "/system/network", "success", "Added the subnet #{Params.text(fields, "cidr")}.")
          rescue error : Hotdish::VMs::Error
            Log.warn { "couldn't add a subnet: #{error.message}" }
            response.status_code = 422
            page(SubnetForm.from_fields(fields), VMPresenter.sentence(error.message))
          end
        end

        def remove : String
          id = context.params.url["id"]?.try(&.to_i64?)
          subnet = id ? Hotdish::VMs::IpPool.find_subnet?(id) : nil
          back = subnet.try(&.ipv6?) ? back_path(Params.from_form(context.params.body)) : "/system/network"
          return redirect_with(context, "/system/network", "error", "No subnet with that ID.") unless id && subnet
          begin
            Hotdish::VMs::IpPool.remove_subnet(id, actor(context))
            redirect_with(context, back, "success", "Removed the subnet #{subnet.cidr}.")
          rescue error : Hotdish::VMs::Error
            redirect_with(context, back, "error", VMPresenter.sentence(error.message))
          end
        end

        def api_ips : String
          raw = request.query_params["host_id"]?
          host_id = raw.try(&.to_i64?)
          raise Hotdish::VMs::ValidationError.new("host_id must be a number") if raw && !raw.empty? && host_id.nil?
          rows, free = NetworkPresenter.ips(host_id)
          {ips: rows, free_count: free}.to_json
        end
      end
    end
  end
end
