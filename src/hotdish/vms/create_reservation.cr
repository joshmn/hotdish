module Hotdish
  module VMs
    class CreateReservation
      def insert_vm(name : String, params : Service::CreateParams, host : Host, image : Image, scripts : Array(Script), firewalls : Array(Firewalls::Firewall), keys : Array(SSHKeys::Key) = [] of SSHKeys::Key) : {Int64, IpPool::Address, String}
        Hotdish.db.transaction do |conn|
          raise ValidationError.new("there's already a VM named #{name}") if conn.query_one?("SELECT 1 FROM vms WHERE name = ?", name, as: Int32)
          v6_only = params.ip_version == "ipv6"
          row_id, provider_mac = v6_only ? {nil, nil} : IpPool.pick(conn, host.id, params.address, exclude: params.extras4)
          new_mac = provider_mac || Service.unique_mac(conn)
          row = Repository::NewVM.new(
            host_id: host.id, name: name, mac: new_mac, image_id: image.id,
            vcpus: params.vcpus, ram_mb: params.ram_mb, disk_gb: params.disk_gb,
            baseline: params.baseline, protected: params.protected,
            username: Images.username_for(image), script_id: scripts.first?.try(&.id)
          )
          id = Repository.new(conn).insert(row)
          CreatedWith.record(conn, id)
          Limits.store(conn, id, Limits.defaults)
          Scripts.assign(conn, id, scripts)
          Firewalls::Repo.assign(conn, id, firewalls.map(&.id))
          SSHKeys.record_for_vm(conn, id, keys)
          reserved = if row_id
                       IpPool.assign(conn, row_id, id, true)
                     else
                       IpPool.reserve_ipv6_in(conn, host.id, id, params.address6, IpPool::VlanMatch.any, true)
                     end
          same_vlan = IpPool::VlanMatch.only(reserved.vlan)
          if !v6_only && params.ip_version == "both" && (params.address6.presence || params.count6 > 0 || IpPool.ipv6_block_in?(conn, host.id, same_vlan))
            IpPool.reserve_ipv6_in(conn, host.id, id, params.address6, same_vlan)
          end
          reserve_extras(conn, host, id, new_mac, params, same_vlan, v6_only)
          conn.exec(Backups::Schedule::INSERT_SQL, id)
          {id, reserved, new_mac}
        end
      rescue error : SQLite3::Exception
        raise ValidationError.new("there's already a VM named #{name}") if VMs.unique_violation?(error) && error.message.to_s.includes?("vms.name")
        raise error
      end

      private def reserve_extras(conn : DB::Connection, host : Host, vm_id : Int64, mac : String, params : Service::CreateParams, same_vlan : IpPool::VlanMatch, v6_only : Bool) : Nil
        specific6 = params.extras6
        unless v6_only
          params.extras4.each { |text| IpPool.reserve_in(conn, host.id, vm_id, text, false, mac, same_vlan) }
          (params.count4 - params.extras4.size).times { IpPool.reserve_in(conn, host.id, vm_id, nil, false, mac, same_vlan) }
        end
        specific6.each { |text| IpPool.reserve_ipv6_in(conn, host.id, vm_id, text, same_vlan) }
        (params.count6 - specific6.size).times { IpPool.reserve_ipv6_in(conn, host.id, vm_id, nil, same_vlan) }
      end

      def abort_create(vm_id : Int64) : Nil
        Hotdish.db.transaction do |conn|
          IpPool.release_in(conn, vm_id)
          conn.exec("DELETE FROM vms WHERE id = ?", vm_id)
        end
      end
    end
  end
end
