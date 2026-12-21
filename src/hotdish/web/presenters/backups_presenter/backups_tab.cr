module Hotdish
  module Web
    module Presenters
      module BackupsPresenter
        class BackupsTab
          def tab(vm : ::Hotdish::VMs::VM, address_limit : Int32) : Tab
            _, next_at = BK::Service.last_and_next(vm.id)
            hosts = RestoreOptions.new.restore_hosts
            available = hosts.select(&.available?)
            addresses, truncated = RestoreOptions.new.free_addresses(available.map(&.id), address_limit)
            rates = available.to_h { |host| {host.id, RestoreEstimates.new.host_rate(host.id)} }
            Tab.new(
              vm, readiness(vm.host_id), items(vm.id), BK::Schedules.for_vm(vm.id), next_at,
              BK::Store.last_drill(vm.id), hosts, vm.host_id, addresses, truncated, RestoreOptions.new.restore_name(vm.name), BK::Store.stored_bytes(vm.id), rates, BK::Destinations.choices, BK::Destinations.override_ids(vm.id), BK::Copies.labels(vm.id)
            )
          end

          def readiness(host_id : Int64? = nil) : Readiness
            s3, unreadable = begin
              {BK::Destinations.choices.any? { |choice| choice.id != 0 || !host_id || BK::S3Targets.configured?(host_id) }, false}
            rescue BK::Unavailable
              {false, true}
            end
            Readiness.new(s3, unreadable, key_present?, host_id)
          end

          def key_present? : Bool
            File.exists?(::Hotdish::Keys.age_identity_path)
          end

          def items(vm_id : Int64) : Array(Item)
            active = ::Hotdish::Jobs.recent(20, vm_id).select { |job| job.kind == "backup" && !job.finished? }
            backups = BK::Service.list(vm_id)
            linked = backups.compact_map(&.job_id).to_set
            pending = active.reject { |job| linked.includes?(job.id) }.map { |job| Item.new(nil, job) }
            chains = BackupChains.new.chain_infos(backups)
            pending + backups.map { |backup| Item.new(backup, backup.job_id.try { |id| active.find { |job| job.id == id } }, chains[backup.id]?) }
          end

          def retry_notes(items : Array(Item), location : Time::Location = Time::Location.local) : {Hash(Int64, String), Set(Int64)}
            notes = {} of Int64 => String
            hidden = Set(Int64).new
            failures = [] of BK::Backup
            items.compact_map(&.backup).select(&.kind.==("scheduled")).sort_by { |backup| {backup.started_at, backup.id} }.each do |backup|
              failures.clear if (first = failures.first?) && backup.started_at - first.started_at > RETRY_WINDOW
              if backup.status == "failed"
                failures << backup
              elsif backup.succeeded? && (first = failures.first?)
                reason = first.error.to_s.downcase.matches?(/timed out|timeout/) ? "timed out" : "failed"
                notes[backup.id] = "#{TRIES[failures.size + 1]? || "another"} try, the #{RestoreTime.new.time_label(first.started_at, location)} run #{reason}"
                failures.each { |failed| hidden << failed.id }
                failures.clear
              else
                failures.clear
              end
            end
            {notes, hidden}
          end
        end
      end
    end
  end
end
