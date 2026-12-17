module Hotdish
  module Backups
    class RestoreAddresses
      def initialize(@host_id : Int64, @source : VMs::VM?, @picked : String?)
      end

      def reserve(vm_id : Int64, host : Host, mac : String, manifest : Manifest) : {VMs::IpPool::Address, VMs::IpPool::Address?}
        source = @source
        picked = @picked
        v6_only = picked.nil? && source.try { |vm| vm.ip_address.nil? && !vm.ipv6_address.nil? } || false
        picked_v6 = picked.try { |text| VMs::IPv6.family(text) == 6 } || false
        v6_ready = (v6_only || picked_v6 || VMs::IpPool.ipv6_block?(@host_id)) && host.ipv6?
        if (v6_only || picked_v6) && !v6_ready
          Hotdish.db.writer.exec("DELETE FROM vms WHERE id = ?", vm_id)
          raise Unavailable.new(host.ipv6_update_message)
        end
        begin
          main = if v6_only || picked_v6
                   VMs::IpPool.reserve_ipv6(@host_id, vm_id, picked, VMs::IpPool::VlanMatch.any, true)
                 else
                   VMs::IpPool.reserve(@host_id, vm_id, picked)
                 end
          extra = if !main.ipv6? && v6_ready && VMs::IpPool.ipv6_block?(@host_id, VMs::IpPool::VlanMatch.only(main.vlan))
                    VMs::IpPool.reserve_ipv6(@host_id, vm_id, nil, VMs::IpPool::VlanMatch.only(main.vlan))
                  end
          reserve_restore_extras(@host_id, vm_id, (main.provider_mac || mac).downcase, main, extra, address_counts(source, manifest), v6_ready)
          {main, extra}
        rescue ex
          VMs::IpPool.release(vm_id)
          Hotdish.db.writer.exec("DELETE FROM vms WHERE id = ?", vm_id)
          raise ex
        end
      end

      private def address_counts(source : VMs::VM?, manifest : Manifest) : {Int32, Int32}
        if source
          held = VMs::IpPool.addresses_for(source.id)
          return {held.count { |entry| !entry.ipv6? }, held.count(&.ipv6?)} unless held.empty?
        end
        v4 = manifest.extra["ipv4_count"]?.try(&.to_i?) || 1
        v6 = manifest.extra["ipv6_count"]?.try(&.to_i?) || 0
        {v4, v6}
      end

      private def reserve_restore_extras(host_id : Int64, vm_id : Int64, mac : String, main : VMs::IpPool::Address, lead6 : VMs::IpPool::Address?, counts : {Int32, Int32}, v6_ready : Bool) : Nil
        same_vlan = VMs::IpPool::VlanMatch.only(main.vlan)
        more4 = counts[0] - (main.ipv6? ? 0 : 1)
        more4.times { VMs::IpPool.reserve(host_id, vm_id, nil, false, mac, same_vlan) }
        return unless v6_ready
        have6 = (main.ipv6? ? 1 : 0) + (lead6 ? 1 : 0)
        return if have6 == 0
        (counts[1] - have6).times { VMs::IpPool.reserve_ipv6(host_id, vm_id, nil, same_vlan) }
      end
    end
  end
end
