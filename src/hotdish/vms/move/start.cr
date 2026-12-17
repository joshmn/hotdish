module Hotdish
  module VMs
    module Move
      class Start
        def initialize(@vm : VM, @host_id : Int64, @address : String?, @force_off : Bool, @typed_name : String, @actor : Audit::Actor, @network_by_hand : Bool = false)
        end

        def call : Int64
          network_by_hand = @network_by_hand
          force_off = @force_off
          address = @address
          vm = @vm
          target_name = Destinations.new.host_name(@host_id) || "host #{@host_id}"
          details = {"to" => target_name, "address" => address.presence || "next free", "force_off" => force_off.to_s}
          details["network_by_hand"] = "yes" if network_by_hand
          Service.guarded(vm, @actor, "vm.move", details) do |current|
            raise ValidationError.new("type #{current.name} to confirm the move") unless @typed_name.strip == current.name
            if force_off && current.protected?
              raise ProtectedError.new("#{current.name} is protected, so it can't be forced off. Move it without forcing it off, or turn protection off first")
            end
            plan, source, target, move_id, reserved, reserved6, extras = Capacity.lock.synchronize do
              checked = Preflight.new.check(current, @host_id, address.presence, probe: false)
              raise Error.new(checked.problems.join(". ")) unless checked.ready?
              if checked.manual_network && !network_by_hand
                raise ValidationError.new("Hot Dish can't write the new address into #{current.name}, so it can't be reached on #{checked.target_name} until you set the address from its Console. Confirm that to move it")
              end
              from = Service.host_for(current)
              to = Hosts.get?(@host_id) || raise Error.new("#{target_name} isn't connected to the panel")
              id, main, main6, more = reserve(current, from, to, checked.ipv6_only ? address.presence : checked.address, checked.ipv6_only, !checked.old_ipv6.nil?)
              {checked, from, to, id, main, main6, more}
            end
            details["disks"] = plan.disks.size.to_s if plan.disks.size > 1
            details["snapshots"] = plan.snapshots.size.to_s unless plan.snapshots.empty?
            begin
              params = {"from" => source.name, "to" => target.name, "address" => reserved.address, "address_id" => reserved.id.to_s, "links" => plan.links.join(","), "force_off" => force_off.to_s}
              params["old_addresses"] = IpPool.addresses_for(current.id).select { |entry| entry.state == "used" }.map(&.address).join(",")
              reserved6.try { |extra| params["ipv6"] = extra.address; params["ipv6_id"] = extra.id.to_s }
              unless extras.empty?
                params["extra"] = extras.map(&.address).join(",")
                params["extra_ids"] = extras.map(&.id).join(",")
              end
              job_id = Service.enqueue_claimed("vm.move", source, current.id, current.name, @actor, params, [source.id, target.id]) do |reporter|
                Runner.new(move_id, current, source, target, reserved, plan.links, force_off, @actor, reporter, reserved6, extras).run
              end
            rescue error
              Hotdish.db.transaction do |conn|
                conn.exec("#{IpPool::RELEASE_ADDRESS_SQL} AND vm_id = ?", reserved.id, current.id)
                IpPool.release_ipv6_reserved_on(conn, target.id, current.id)
                IpPool.release_reserved_on(conn, target.id, current.id)
                conn.exec(IpPool::DROP_FREE_V6_SQL)
                conn.exec("DELETE FROM vm_moves WHERE id = ?", move_id)
              end
              raise error
            end
            Moving.attach_job(move_id, job_id)
            Repo.publish_state(current.id)
            job_id
          end
        end

        private def reserve(vm : VM, source : Host, target : Host, address : String?, ipv6_only : Bool, ipv6 : Bool) : {Int64, IpPool::Address, IpPool::Address?, Array(IpPool::Address)}
          Hotdish.db.transaction do |conn|
            if conn.query_one("SELECT COUNT(*) FROM backups WHERE vm_id = ? AND status = 'running'", vm.id, as: Int64) > 0
              raise BusyError.new("#{vm.name} is being backed up. Move it after the backup finishes")
            end
            if conn.query_one("SELECT COUNT(*) FROM vm_moves WHERE vm_id = ? AND state IN ('running', 'switched')", vm.id, as: Int64) > 0
              raise BusyError.new("#{vm.name} is already moving")
            end
            reserved = if ipv6_only
                         IpPool.reserve_ipv6_in(conn, target.id, vm.id, address, IpPool::VlanMatch.any, true)
                       else
                         IpPool.reserve_in(conn, target.id, vm.id, address, false)
                       end
            same_vlan = IpPool::VlanMatch.only(reserved.vlan)
            reserved6 = ipv6 && !ipv6_only ? IpPool.reserve_ipv6_in(conn, target.id, vm.id, nil, same_vlan) : nil
            held = IpPool.addresses_for(vm.id).select { |entry| entry.state == "used" }
            mac = (reserved.provider_mac || vm.mac).downcase
            extras = [] of IpPool::Address
            (held.count { |entry| !entry.ipv6? } - (ipv6_only ? 0 : 1)).times do
              extras << IpPool.reserve_in(conn, target.id, vm.id, nil, false, mac, same_vlan)
            end
            (held.count(&.ipv6?) - 1).times do
              extras << IpPool.reserve_ipv6_in(conn, target.id, vm.id, nil, same_vlan)
            end
            move_id = conn.exec(
              "INSERT INTO vm_moves (vm_id, vm_name, source_host_id, target_host_id, address_id) VALUES (?, ?, ?, ?, ?)",
              vm.id, vm.name, source.id, target.id, reserved.id
            ).last_insert_id
            {move_id, reserved, reserved6, extras}
          end
        end
      end
    end
  end
end
