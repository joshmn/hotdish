module Hotdish
  module Web
    module Presenters
      module BackupsPresenter
        record Tab,
          vm : ::Hotdish::VMs::VM,
          readiness : Readiness,
          items : Array(Item),
          schedule : BK::Schedule,
          next_at : Int64?,
          last_drill : BK::Drill?,
          hosts : Array(HostChoice),
          host_id : Int64,
          free_addresses : Array(FreeIp),
          ip_truncated : Bool,
          restore_name : String,
          stored_bytes : Int64? = nil,
          rates : Hash(Int64, HostRate) = {} of Int64 => HostRate,
          destinations : Array(BK::Destinations::Choice) = [] of BK::Destinations::Choice,
          selected_ids : Array(Int64) = [] of Int64,
          copies : Hash(Int64, Array(String)) = {} of Int64 => Array(String) do
          def busy? : Bool
            items.any?(&.running?)
          end

          def empty? : Bool
            items.empty?
          end

          def available_hosts : Array(HostChoice)
            hosts.select(&.available?)
          end

          def can_restore? : Bool
            !available_hosts.empty? && !free_addresses.empty?
          end

          def succeeded_count : Int32
            items.count { |item| item.backup.try(&.succeeded?) || false }
          end

          def buckets : Hash(Int64, Array(String))
            entries = items.compact_map(&.backup).select(&.succeeded?).map { |backup| BK::Retention::Entry.new(backup.id, backup.started_time, backup.total_bytes, backup.parent_id) }
            BK::Retention.buckets(entries, schedule.keep_daily, schedule.keep_weekly, Time::Location.local, schedule.keep_monthly)
          end

          def item_for(backup_id : Int64?) : Item?
            return unless backup_id
            items.find { |item| item.backup.try(&.id) == backup_id }
          end

          def default_restore_item : Item?
            items.find(&.restorable?)
          end

          def target(item : Item, now : Time = Time.local) : RestoreTarget?
            backup = item.backup || return
            BackupsPresenter.restore_target(backup, item.chain, hosts, rates, now)
          end

          def panel(item : Item, open : Bool, now : Time = Time.local) : RestorePanel?
            chosen = target(item, now) || return
            RestorePanel.new(chosen, vm, readiness, hosts, free_addresses, ip_truncated, restore_name, BackupsPresenter.vm_tab_path(vm.name), open)
          end
        end
      end
    end
  end
end
