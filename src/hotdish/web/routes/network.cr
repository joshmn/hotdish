require "kemal"
require "json"
require "../helpers"
require "../../vms/ip_pool"
require "../../vms/vm"
require "./vms"

module Hotdish
  module Web
    record SubnetBlock,
      subnet : Hotdish::VMs::IpPool::Subnet,
      addresses : Array(Hotdish::VMs::IpPool::Address) do
      def count(state : String) : Int32
        addresses.count { |address| address.state == state }
      end
    end

    record HostNetwork, host : HostRow, blocks : Array(SubnetBlock), free_count : Int32

    record SubnetForm, host_id : Int64?, cidr : String, gateway : String, dns : String, excluded : String do
      def self.defaults : SubnetForm
        new(nil, "", "", Hotdish::Settings.get("vm.dns", "").split(',').map(&.strip).reject(&.empty?).join(", "), "")
      end
    end

    module NetworkPresenter
      def self.split(raw : String?) : Array(String)
        (raw || "").split(/[,\s]+/).map(&.strip).reject(&.empty?)
      end

      def self.networks : Array(HostNetwork)
        VMPresenter.host_rows.map do |host|
          blocks = Hotdish::VMs::IpPool.subnets(host.id).map do |subnet|
            SubnetBlock.new(subnet, Hotdish::VMs::IpPool.addresses(subnet.id))
          end
          HostNetwork.new(host, blocks, Hotdish::VMs::IpPool.free_count(host.id))
        end
      end

      def self.vm_names : Hash(Int64, String)
        Hotdish::VMs::Repo.all.to_h { |vm| {vm.id, vm.name} }
      end
    end

    module Routes
      module Network
        extend Helpers

        def self.draw : Nil
          get "/system/network" do |env|
            page(env)
          end

          post "/system/network/subnets" do |env|
            add(env)
          end

          post "/system/network/subnets/:id/remove" do |env|
            remove(env)
          end

          get "/api/v1/ips" do |env|
            api_ips(env)
          end
        end

        def self.page(env : HTTP::Server::Context, form : SubnetForm = SubnetForm.defaults, error : String? = nil) : String
          title = "Network"
          nav = "network"
          networks = NetworkPresenter.networks
          vm_names = NetworkPresenter.vm_names
          hosts = networks.map(&.host)
          render "src/views/network/index.ecr", "src/views/layout.ecr"
        end

        def self.add(env : HTTP::Server::Context) : String
          body = env.params.body
          form = SubnetForm.new(body["host_id"]?.try(&.to_i64?), (body["cidr"]? || "").strip, (body["gateway"]? || "").strip, body["dns"]? || "", body["excluded"]? || "")
          host_id = form.host_id
          unless host_id
            env.response.status_code = 422
            return page(env, form, "Pick a host for this subnet.")
          end
          begin
            Hotdish::VMs::IpPool.add_subnet(host_id, form.cidr, form.gateway, NetworkPresenter.split(form.dns), NetworkPresenter.split(form.excluded), actor(env))
            redirect_with(env, "/system/network", "success", "Added #{form.cidr}.")
          rescue error : Hotdish::VMs::Error
            Log.for("network").warn { "couldn't add subnet #{form.cidr}: #{error.message}" }
            env.response.status_code = 422
            page(env, form, VMPresenter.sentence(error.message))
          end
        end

        def self.remove(env : HTTP::Server::Context) : String
          id = env.params.url["id"]?.try(&.to_i64?)
          subnet = id ? Hotdish::VMs::IpPool.find_subnet?(id) : nil
          return redirect_with(env, "/system/network", "error", "No subnet with that ID.") unless id && subnet
          Hotdish::VMs::IpPool.remove_subnet(id, actor(env))
          redirect_with(env, "/system/network", "success", "Removed the subnet #{subnet.cidr}.")
        rescue error : Hotdish::VMs::Error
          redirect_with(env, "/system/network", "error", VMPresenter.sentence(error.message))
        end

        def self.api_ips(env : HTTP::Server::Context) : String
          env.response.content_type = "application/json"
          raw = env.params.query["host_id"]?
          host_id = raw.try(&.to_i64?)
          if raw && !raw.empty? && host_id.nil?
            env.response.status_code = 422
            return {error: "host_id must be a number"}.to_json
          end
          names = NetworkPresenter.vm_names
          rows = Hotdish::VMs::IpPool.subnets(host_id).flat_map do |subnet|
            Hotdish::VMs::IpPool.addresses(subnet.id).map do |address|
              {
                address: address.address, state: address.state, vm_id: address.vm_id, vm: address.vm_id.try { |id| names[id]? },
                subnet_id: subnet.id, subnet: subnet.cidr, host_id: subnet.host_id, gateway: address.gateway, prefix: address.prefix,
              }
            end
          end
          free = host_id ? Hotdish::VMs::IpPool.free_count(host_id) : rows.count { |row| row[:state] == "free" }
          {ips: rows, free_count: free}.to_json
        end
      end
    end
  end
end
