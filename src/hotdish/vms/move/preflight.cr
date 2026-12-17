module Hotdish
  module VMs
    module Move
      class Preflight
        def check(vm : VM, host_id : Int64, address : String? = nil, probe : Bool = true) : Plan
          current = Repo.find!(vm.id)
          problems = [] of String
          source = Hosts.get?(current.host_id)
          source_name = Destinations.new.host_name(current.host_id)
          target_name = Destinations.new.host_name(host_id) || raise NotFoundError.new("there's no host with id #{host_id}")
          raise ValidationError.new("#{current.name} is already on #{target_name}") if host_id == current.host_id
          problems << status_problem(current) unless current.ready?
          problems << GuestNetwork.refusal(current.name, "give it an address on another host") unless GuestNetwork.managed?(current.id)
          problems << "#{current.name} is already moving" if Moving.active?(current.id)
          if Hotdish.db.reader.query_one?("SELECT iso_name FROM vm_iso_installs WHERE vm_id = ? AND ejected_at IS NULL", current.id, as: String)
            problems << "#{current.name} still has an ISO in its CD drive. Eject it first, since the ISO stays on this host"
          end
          if pending = IpPool.reserved_for(current.id)
            problems << Reservations.refusal(current.name, pending.address)
          end
          held = IpPool.addresses_for(current.id)
          old_ipv6 = held.find(&.ipv6?)
          ipv6_only = !old_ipv6.nil? && held.none? { |entry| !entry.ipv6? }
          parts = Networking.split(held)
          old_extras = parts.try(&.[2]) || [] of IpPool::Address
          data_disks = Hotdish.db.reader.query_all("SELECT name FROM vm_disks WHERE vm_id = ? ORDER BY name", current.id, as: String)
          primary = ipv6_only ? nil : IpPool.lead_for(current.id, 4)
          arch = Destinations.new.arch_of(current.host_id)
          if problem = Destinations.new.target_problem(current, host_id, target_name, arch)
            problems << problem
          end

          source_info = nil
          disk = nil
          running = false
          snapshot_names = [] of String
          stale_source = false
          if source.nil? || !Destinations.new.online?(source)
            problems << "#{source_name || "The host #{current.name} is on"} is offline"
          else
            begin
              source_info = source.move_info
              snapshot_names = source.list_snapshots(current.name).map(&.name)
              if !data_disks.empty? || !snapshot_names.empty?
                unless Destinations.new.supports_disks?(source)
                  stale_source = true
                  problems << "#{Destinations.new.disks_update_message(source.name)}. #{current.name} has #{Summary.new.layers_words(data_disks, snapshot_names)}"
                end
              end
              disk = source.move_source(current.name)
              running = source.domain(current.name).try { |info| !info.state.shut_off? } || false
            rescue error : Host::Error
              problems << (error.message || "couldn't check #{source.name}")
            end
          end
          if !data_disks.empty? || !snapshot_names.empty?
            if (target_host = Hosts.get?(host_id)) && Destinations.new.online?(target_host) && !Destinations.new.supports_disks?(target_host)
              problems << "#{Destinations.new.disks_update_message(target_name)}. #{current.name} has #{Summary.new.layers_words(data_disks, snapshot_names)}"
            end
          end
          disk.try { |found| problems.concat(source_problems(current.name, found, data_disks)) } unless stale_source

          picked = ipv6_only ? nil : peek_address(host_id, address, problems, target_name)
          if picked
            extra4 = held.count { |entry| !entry.ipv6? } - 1
            if extra4 > 0
              mac = (picked.provider_mac || current.mac).downcase
              room = IpPool.free_extra_count(host_id, IpPool::VlanMatch.only(picked.vlan), mac)
              room -= 1 if picked.free? && (picked.provider_mac.nil? || picked.provider_mac.try(&.downcase) == mac)
              if room < extra4
                where = picked.vlan.try { |tag| " on VLAN #{tag}, which #{picked.address} is on" } || ""
                problems << "#{target_name} has #{room} free #{room == 1 ? "address" : "addresses"}#{where} for #{current.name}'s #{extra4} extra #{extra4 == 1 ? "address" : "addresses"}. Add more on its Network tab first, or remove some of #{current.name}'s extra addresses"
              end
            end
          end
          block = nil
          if old_ipv6 && (ipv6_only || picked)
            same_vlan = ipv6_only ? IpPool::VlanMatch.any : IpPool::VlanMatch.only(picked.try(&.vlan))
            block = IpPool.ipv6_room?(host_id, same_vlan)
            if block.nil?
              where = picked.try(&.vlan).try { |tag| " on VLAN #{tag}, which #{picked.try(&.address)} is on" } || ""
              problems << "#{target_name} has no IPv6 block with a free address#{where}. Add one on its Network tab first, or remove #{current.name}'s IPv6 address"
            elsif ipv6_only && (wanted = address.presence)
              value = IPv6.parse?(wanted)
              problems << "#{wanted} isn't in #{target_name}'s IPv6 blocks" unless value && IpPool.ipv6_blocks(host_id).any? { |subnet| IPv6::Cidr.parse(subnet.cidr).contains?(value) }
            end
          end
          target = Hosts.get?(host_id)
          target_info = nil
          if target && Destinations.new.online?(target)
            begin
              target_info = target.move_info
            rescue Host::Error
            end
          end
          if disk && target_info && target_info.disk_free_bytes > 0 && target_info.disk_free_bytes < disk.total_bytes + SPARE_BYTES
            problems << "#{target_name} has #{Summary.new.human_bytes(target_info.disk_free_bytes)} free for disks and #{current.name} needs #{Summary.new.human_bytes(disk.total_bytes + SPARE_BYTES)}"
          end

          links = Links.new.links_for(host_id, source_info, target_info)
          rate = ASSUMED_RATE
          measured = false
          if probe && problems.empty? && source && target && !links.empty?
            begin
              transfer = Links.new.probe_link(current.name, source, target, links)
              rate = {transfer.rate, 1_i64}.max
              measured = true
              links = [transfer.address] + links.reject { |link| link == transfer.address }
            rescue error : Host::Error | Error
              problems << "#{source.name} can't reach #{target_name} to copy the disk. #{Summary.new.reach_advice(source.name, target_name)} The error was: #{error.message}"
            end
          end
          problems << "Hot Dish doesn't know any address for #{target_name} that #{source_name} could use" if links.empty? && source_info && target_info

          via = links.first?.try { |link| Links.new.tailscale?(link) || link == target_info.try(&.tailscale) ? "Tailscale" : "#{target_name}'s address #{link}" }
          extra_gb = Hotdish.db.reader.query_one("SELECT COALESCE(SUM(size_gb), 0) FROM vm_disks WHERE vm_id = ?", current.id, as: Int64)
          bytes = disk.try(&.total_bytes) || (current.disk_gb + extra_gb) * GIB
          manual = GuestOs.profile_for(current).nil?
          copy = bytes // {rate, 1_i64}.max
          low = SHUTDOWN_GUESS + copy + PREPARE_GUESS + BOOT_GUESS
          high = Service.shutdown_timeout.total_seconds.to_i64 + copy + PREPARE_GUESS * 2 + BOOT_GUESS * 2
          Plan.new(
            vm_id: current.id,
            vm_name: current.name,
            source_id: current.host_id,
            source_name: source_name || "host #{current.host_id}",
            target_id: host_id,
            target_name: target_name,
            address: picked.try(&.address),
            vlan: ipv6_only ? block.try(&.vlan) : picked.try(&.vlan),
            new_mac: picked.try(&.provider_mac).try { |mac| mac.downcase == current.mac.downcase ? nil : mac.downcase },
            old_address: primary.try(&.address),
            tailscale_ip: current.tailscale_ip,
            links: links,
            via: via,
            rate: rate,
            measured: measured,
            disk_bytes: bytes,
            virtual_bytes: disk.try { |found| found.all_files.select(&.top).sum(0_i64, &.virtual_bytes) } || (current.disk_gb + extra_gb) * GIB,
            downtime_seconds: low,
            downtime_high_seconds: high,
            running: running,
            protected: current.protected?,
            private_networks: private_network_names(current.id),
            firewalls: Firewalls::Repo.for_vm(current.id).map(&.name),
            problems: problems.uniq,
            ipv6_block: block.try(&.cidr),
            old_ipv6: old_ipv6.try(&.address),
            ipv6_only: ipv6_only,
            disks: disk.try { |found| plan_disks(current.name, found) } || [] of PlanDisk,
            snapshots: snapshot_names,
            manual_network: manual,
            new_prefix: manual ? picked.try(&.prefix) : nil,
            new_gateway: manual ? picked.try(&.gateway) : nil,
            new_dns: manual ? (picked.try(&.dns) || [] of String) : [] of String,
            old_extras: old_extras.map(&.address)
          )
        end

        def source_problems(name : String, disk : HostTypes::MoveSource, data_disks : Array(String)) : Array(String)
          problems = [] of String
          files = disk.all_files
          odd = files.reject { |file| file.format == "qcow2" }
          odd.each { |file| problems << "#{file.name == File.basename(disk.disk_path) ? "#{name}'s disk" : file.name} is #{file.format}, but only qcow2 disks can move" }
          files.group_by(&.drive).each_value do |chain|
            if backing = chain.first.backing
              problems << "#{name}'s disk depends on another file (#{backing}), so it can't be copied on its own"
            end
          end
          unless disk.files.empty?
            copied = disk.files.reject(&.backing).compact_map { |file| file.name.match(/\A#{Regex.escape(name)}_([a-z][a-z0-9]*)\.qcow2\z/).try(&.[1]) }.sort
            unless copied == data_disks.sort
              problems << "#{name}'s extra disks in Hot Dish (#{data_disks.join(", ").presence || "none"}) don't match the disks on its host (#{copied.join(", ").presence || "none"}). Check its Extra disks list first"
            end
          end
          problems
        end

        def plan_disks(name : String, disk : HostTypes::MoveSource) : Array(PlanDisk)
          disk.all_files.group_by(&.drive).map do |drive, chain|
            base = chain.first.name
            label = base.match(/\A#{Regex.escape(name)}_([a-z][a-z0-9]*)\.qcow2\z/).try(&.[1]) || "main"
            PlanDisk.new(label, drive, chain.size, chain.sum(0_i64, &.bytes), chain.last.virtual_bytes)
          end
        end

        private def peek_address(host_id : Int64, wanted : String?, problems : Array(String), target_name : String) : IpPool::Address?
          if requested = wanted.presence
            found = IpPool.find_address?(host_id, requested)
            unless found
              problems << "#{requested} isn't in #{target_name}'s IP pool"
              return nil
            end
            problems << "#{found.address} is already in use on #{target_name}" unless found.free?
            return found
          end
          found = Hotdish.db.reader.query_one?(
            "#{IpPool::ADDRESS_SELECT} WHERE s.host_id = ? AND i.state = 'free' ORDER BY s.id, i.position LIMIT 1", host_id
          ) { |rs| IpPool::Address.from_rs(rs) }
          found
        end

        private def status_problem(vm : VM) : String
          case vm.status
          when "provisioning" then "#{vm.name} is still being created"
          when "deleting"     then "#{vm.name} is being deleted"
          when "rescue"       then "#{vm.name} is in rescue mode. Leave rescue mode first, then move it"
          else                     "#{vm.name} failed to create. Clean it up or delete it"
          end
        end

        private def private_network_names(vm_id : Int64) : Array(String)
          Hotdish.db.reader.query_all(
            "SELECT n.name FROM private_network_members m JOIN private_networks n ON n.id = m.network_id WHERE m.vm_id = ? ORDER BY n.name", vm_id, as: String
          )
        end
      end
    end
  end
end
