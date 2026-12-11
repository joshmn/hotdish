require "./vm_presenter"

module Hotdish
  module Web
    module Presenters
      module NetworkPresenter
        def self.networks : Array(HostNetwork)
          VMPresenter.host_rows.map do |host|
            blocks = Hotdish::VMs::IpPool.subnets(host.id).map do |subnet|
              SubnetBlock.new(subnet, Hotdish::VMs::IpPool.addresses(subnet.id))
            end
            HostNetwork.new(host, blocks, Hotdish::VMs::IpPool.free_count(host.id))
          end
        end

        def self.ipv4_rows(networks : Array(HostNetwork)) : Array({HostRow, SubnetBlock})
          networks.flat_map do |network|
            network.blocks.reject(&.subnet.ipv6?).map { |block| {network.host, block} }
          end
        end

        def self.ipv6_rows(networks : Array(HostNetwork)) : Array({Int64, String, SubnetBlock})
          networks.flat_map do |network|
            network.blocks.select(&.subnet.ipv6?).map { |block| {network.host.id, network.host.name, block} }
          end
        end

        def self.vm_names : Hash(Int64, String)
          Hotdish::VMs::Repo.all.to_h { |vm| {vm.id, vm.name} }
        end

        def self.ips(host_id : Int64?)
          names = vm_names
          rows = Hotdish::VMs::IpPool.subnets(host_id).flat_map do |subnet|
            Hotdish::VMs::IpPool.addresses(subnet.id).map do |address|
              {
                address: address.address, state: address.state, vm_id: address.vm_id, vm: address.vm_id.try { |id| names[id]? },
                subnet_id: subnet.id, subnet: subnet.cidr, host_id: subnet.host_id, gateway: address.gateway, prefix: address.prefix,
                vlan: subnet.vlan, family: subnet.family,
              }
            end
          end
          free = host_id ? Hotdish::VMs::IpPool.free_count(host_id) : rows.count { |row| row[:state] == "free" }
          {rows, free}
        end
      end
    end
  end
end
