module Hotdish
  module Web
    module Presenters
      module VMPresenter
        class Listing
          def host_offline?(host_id : Int64) : Bool
            Hotdish.db.reader.query_one?("SELECT status FROM hosts WHERE id = ?", host_id, as: String) == "offline"
          end

          def state(vm : Hotdish::VMs::VM, stats : HostTypes::DomainStats?, moving : Bool? = nil) : String
            return vm.status unless vm.ready?
            return "moving" if moving.nil? ? Hotdish::VMs::Moving.active?(vm.id) : moving
            return "host_offline" if host_offline?(vm.host_id)
            live = stats ? stats.state.to_s.underscore : "unknown"
            return "shutting_down" if live == "shutdown" || (live == "running" && vm.desired_state == "stopped")
            live
          end

          def host_rows(with_stats : Bool = false) : Array(HostRow)
            rows = Hotdish.db.reader.query_all("SELECT id, name, kind, status, last_seen_at, accepts_new_vms FROM hosts ORDER BY id") do |rs|
              {rs.read(Int64), rs.read(String), rs.read(String), rs.read(String), rs.read(Int64?), rs.read(Int64) != 0}
            end
            rows.map do |(id, name, kind, status, seen, accepts)|
              HostRow.new(id, name, kind, status, seen, with_stats ? Monitoring.latest_host(id) : nil, accepts)
            end
          end

          def rows(vms : Array(Hotdish::VMs::VM)) : Array(VmRow)
            hosts = host_rows.to_h { |host| {host.id, host.name} }
            images = Hotdish::VMs::Images.all.to_h { |image| {image.id, image.name} }
            times = Backups::Service.last_and_next_all(vms.map(&.id))
            moving = Hotdish::VMs::Moving.active_ids
            failed = failed_backup_ids(vms.map(&.id))
            waiting = Hotdish::VMs::Pending.waiting_ids
            restarts = Hotdish::VMs::Restarts.all.to_h { |entry| {entry.vm_id, entry.run_at} }
            vms.map do |vm|
              stats = Monitoring.latest_vm(vm.name)
              last, following = times[vm.id]? || {nil.as(Int64?), nil.as(Int64?)}
              VmRow.new(vm, hosts[vm.host_id]? || "unknown", images[vm.image_id]? || "unknown", state(vm, stats, moving.includes?(vm.id)), stats, last, following, failed.includes?(vm.id), vm.ready? && waiting.includes?(vm.id), restarts[vm.id]?)
            end
          end

          def failed_backup_ids(vm_ids : Array(Int64)) : Set(Int64)
            found = Set(Int64).new
            return found if vm_ids.empty?
            marks = vm_ids.map { "?" }.join(", ")
            args = vm_ids.map(&.as(DB::Any))
            sql = "SELECT vm_id FROM backups WHERE status = 'failed' AND id IN (SELECT MAX(id) FROM backups WHERE kind != 'database' AND status != 'pruned' AND vm_id IN (#{marks}) GROUP BY vm_id)"
            Hotdish.db.reader.query(sql, args: args) do |rs|
              rs.each { found << rs.read(Int64) }
            end
            found
          end

          def free_addresses(host_id : Int64?, same_vlan : Hotdish::VMs::IpPool::VlanMatch = Hotdish::VMs::IpPool::VlanMatch.any) : {Array(FreeAddress), Bool}
            found = [] of FreeAddress
            truncated = false
            Hotdish::VMs::IpPool.subnets(host_id).group_by(&.host_id).each do |owner, subnets|
              taken = 0
              subnets.each do |subnet|
                next unless same_vlan.allows?(subnet.vlan)
                if taken >= ADDRESS_LIMIT
                  truncated = true
                  break
                end
                Hotdish::VMs::IpPool.addresses(subnet.id).each do |address|
                  next unless address.free?
                  if taken >= ADDRESS_LIMIT
                    truncated = true
                    break
                  end
                  found << FreeAddress.new(address.address, owner, subnet.cidr, subnet.vlan)
                  taken += 1
                end
              end
            end
            {found, truncated}
          end
        end
      end
    end
  end
end
