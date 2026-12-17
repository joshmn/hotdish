module Hotdish
  module Web
    module Presenters
      module BackupsPresenter
        class RestoreOptions
          def restore_hosts : Array(HostChoice)
            closed = ::Hotdish::VMs::Intake.closed_ids
            ::Hotdish::Hosts.all.sort_by(&.id).map do |host|
              reason = if !host.online?
                         "offline"
                       elsif closed.includes?(host.id)
                         "closed to new VMs"
                       end
              HostChoice.new(host.id, host.name, reason)
            end
          end

          def free_addresses(host_ids : Array(Int64), limit : Int32) : {Array(FreeIp), Bool}
            found = [] of FreeIp
            return {found, false} if host_ids.empty?
            marks = host_ids.map { "?" }.join(", ")
            args = host_ids.map(&.as(DB::Any)) << (limit + 1).to_i64
            truncated = false
            Hotdish.db.reader.query(<<-SQL, args: args) do |rs|
              SELECT address, host_id, cidr, vlan, rank FROM (
                SELECT i.address, s.host_id, s.cidr, s.vlan, ROW_NUMBER() OVER (PARTITION BY s.host_id ORDER BY s.id, i.position) AS rank
                FROM ips i JOIN subnets s ON s.id = i.subnet_id
                WHERE i.state = 'free' AND s.host_id IN (#{marks})
              ) WHERE rank <= ? ORDER BY host_id, rank
              SQL
              rs.each do
                address, host_id, cidr, vlan, rank = rs.read(String), rs.read(Int64), rs.read(String), rs.read(Int64?), rs.read(Int64)
                if rank > limit
                  truncated = true
                  next
                end
                found << FreeIp.new(address, host_id, cidr, vlan.try(&.to_i32))
              end
            end
            {found, truncated}
          end

          def restore_target(backup : BK::Backup, chain : ChainInfo?, hosts : Array(HostChoice), rates : Hash(Int64, HostRate), now : Time = Time.local, fallback_host : Int64? = nil) : RestoreTarget
            bytes = chain.try(&.restore_bytes) || backup.total_bytes
            estimates = hosts.select(&.available?).to_h do |choice|
              {choice.id, RestoreEstimates.new.estimate_sentence(bytes, choice.name, RestoreEstimates.new.estimate(bytes, rates[choice.id]? || HostRate.new(nil, 0)))}
            end
            RestoreTarget.new(backup, chain, RestoreTime.new.when_label(backup.started_at, now), RestoreTime.new.age_text(now.to_unix - backup.started_at), bytes, BackupsPresenter.default_host(hosts, backup.host_id, fallback_host), estimates)
          end

          def panel_for(backup : BK::Backup, now : Time = Time.local) : RestorePanel
            chain = BackupChains.new.chain_infos([backup])[backup.id]?
            hosts = restore_hosts
            available = hosts.select(&.available?)
            addresses, truncated = free_addresses(available.map(&.id), ADDRESS_LIMIT)
            rates = available.to_h { |host| {host.id, RestoreEstimates.new.host_rate(host.id)} }
            target = restore_target(backup, chain, hosts, rates, now)
            RestorePanel.new(target, nil, BackupsTab.new.readiness(backup.host_id), hosts, addresses, truncated, restore_name(backup.vm_name), "/backups", true)
          end

          def restore_name(vm_name : String) : String
            base = vm_name.matches?(/\A[a-z]/) ? vm_name : "vm-#{vm_name}"
            base = base[0, NAME_LIMIT - RESTORE_SUFFIX.size - 3].rstrip('-')
            candidate = "#{base}#{RESTORE_SUFFIX}"
            (2..99).each do |number|
              break unless name_taken?(candidate)
              candidate = "#{base}#{RESTORE_SUFFIX}-#{number}"
            end
            candidate
          end

          def name_taken?(name : String) : Bool
            !Hotdish.db.reader.query_one?("SELECT 1 FROM vms WHERE name = ?", name, as: Int32).nil?
          end
        end
      end
    end
  end
end
