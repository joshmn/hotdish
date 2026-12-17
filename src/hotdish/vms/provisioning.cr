module Hotdish
  module VMs
    class Provisioning
      def create_extras(address : IpPool::Address, networks : Array(PrivateNetworks::Network)) : Hash(String, String)
        extras = {} of String => String
        address.vlan.try { |vlan| extras["vlan"] = vlan.to_s }
        extras["private_networks"] = networks.map(&.name).join(", ") unless networks.empty?
        extras
      end

      def join_private_networks(vm_id : Int64, networks : Array(PrivateNetworks::Network), actor : Audit::Actor, reporter : Jobs::Reporter) : Nil
        return if networks.empty?
        vm = Repo.find?(vm_id)
        return unless vm
        networks.each do |network|
          begin
            job_id = PrivateNetworks::Service.join(network, vm, actor)
            reporter.log("started job #{job_id} to add #{vm.name} to the private network #{network.name}")
          rescue error : Error | Host::Error
            reporter.log("couldn't add #{vm.name} to the private network #{network.name}. #{error.message}")
          end
        end
      end

      def enqueue_create(host : Host, vm_id : Int64, spec : HostTypes::ProvisionSpec, address : IpPool::Address, networks : Array(PrivateNetworks::Network), actor : Audit::Actor, note : String? = nil) : Int64
        params = {"image" => spec.image.name, "address" => address.address, "vcpus" => spec.vcpus.to_s, "ram_mb" => spec.ram_mb.to_s, "disk_gb" => spec.disk_gb.to_s}
        spec.network.ipv6.try { |extra| params["ipv6"] = extra.address }
        params["extra_addresses"] = spec.network.extra.map(&.address).join(",") unless spec.network.extra.empty?
        params["private_network_ids"] = networks.map(&.id).join(",") unless networks.empty?
        Service.enqueue_claimed("vm.create", host, vm_id, spec.name, actor, params.merge(create_extras(address, networks))) do |reporter|
          note.try { |text| reporter.log(text) }
          run_create(host, vm_id, spec, address, actor, reporter)
          join_private_networks(vm_id, networks, actor, reporter)
        end
      end

      private def run_create(host : Host, vm_id : Int64, spec : HostTypes::ProvisionSpec, address : IpPool::Address, actor : Audit::Actor, reporter : Jobs::Reporter) : Nil
        Service.complete_create(vm_id, spec.name, address.id, address.address, actor, reporter) do
          key = Tailscale.auth_key_for(spec.name)
          reporter.log("no Tailscale key is set, so #{spec.name} won't join the tailnet") unless key
          network = Vlans.network_for(host, spec.network, address.vlan, reporter)
          Service.prepare_ipv6(host, network, reporter)
          final_spec = spec.copy_with(tailscale_auth_key: key, network: network)
          uuid = host.provision(final_spec, reporter)
          after_provision(host, vm_id, network, reporter)
          uuid
        end
      end

      def after_provision(host : Host, vm_id : Int64, network : HostTypes::NetworkSpec, reporter : Jobs::Reporter) : Nil
        created = Repo.find?(vm_id) || return
        CachedImages.note_image_id(host.id, created.image_id)
        GuestNetworkUpdate.new.finish_extras(host, created, network, reporter, true)
      end
    end
  end
end
