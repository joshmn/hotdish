module Hotdish
  module Backups
    module Commands
      class RunRestoreAsNew
        def initialize(@vm_id : Int64?, @name : String, @backup_id : Int64, @main : VMs::IpPool::Address?, @ipv6 : VMs::IpPool::Address?, @actor : Audit::Actor, @reporter : Jobs::Reporter)
        end

        def call : Nil
          ipv6 = @ipv6
          main = @main
          vm_id = @vm_id
          id = vm_id || raise Error.new("#{@name} was deleted before the restore started")
          vm = VMs::Repo.find?(id) || raise Error.new("#{@name} was deleted before the restore started")
          host = Hosts.get?(vm.host_id) || raise Unavailable.new("the host isn't connected")
          FinishRestoreNew.new(id, @name, main.try(&.id), host, @backup_id, @actor, @reporter).call do
            @reporter.check_cancelled!
            raise Unavailable.new("host #{host.name} is offline") unless host.online?
            backup = Store.backup(@backup_id) || raise NotFound.new("there's no backup #{@backup_id}")
            address = main || raise Error.new("the address reserved for #{@name} is gone, start the restore again")
            links_from = host.id != backup.host_id ? S3Targets.for_host(backup.host_id) : nil
            ready = on_vlan(host, RestoreRequests.new.new_request(vm, backup, host, address, ipv6), id, @reporter)
            ready.network.try { |network| VMs::Networking.prepare_ipv6(host, network, @reporter) }
            ready = PresignedRestore.new.with_urls(ready, links_from, ready.expected_size_bytes, @reporter) if links_from
            PresignedRestore.new.redacting(ready) { host.restore(ready, @reporter) }
            ready.network
          end
        end

        private def on_vlan(host : Host, request : HostTypes::RestoreRequest, vm_id : Int64, reporter : Jobs::Reporter) : HostTypes::RestoreRequest
          network = request.network
          vlan = Hotdish.db.reader.query_one?(
            "SELECT s.vlan FROM ips i JOIN subnets s ON s.id = i.subnet_id WHERE i.vm_id = ? AND i.state IN ('reserved', 'used') ORDER BY i.is_primary DESC, i.id LIMIT 1", vm_id, as: Int64?
          )
          return request unless network && vlan
          reporter.phase("setting up vlan #{vlan} on #{host.name}")
          bridge = VMs::Vlans.ensure_bridge(host, network.bridge, vlan.to_i32)
          reporter.log("vlan #{vlan} goes through bridge #{bridge} on #{host.name}")
          request.copy_with(network: network.copy_with(bridge: bridge))
        end
      end
    end
  end
end
