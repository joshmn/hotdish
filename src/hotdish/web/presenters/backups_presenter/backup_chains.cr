module Hotdish
  module Web
    module Presenters
      module BackupsPresenter
        class BackupChains
          def chain_infos(backups : Array(BK::Backup)) : Hash(Int64, ChainInfo)
            by_id = backups.to_h { |backup| {backup.id, backup} }
            dependents = Hash(Int64, Int32).new(0)
            backups.each do |backup|
              next unless backup.status.in?("succeeded", "running")
              backup.parent_id.try { |id| dependents[id] += 1 }
            end
            infos = {} of Int64 => ChainInfo
            backups.each do |backup|
              next unless backup.succeeded?
              if backup.full?
                infos[backup.id] = ChainInfo.new(true, 0, backup.total_bytes, dependents[backup.id], false, nil)
                next
              end
              members = walk(backup, by_id)
              if members
                earlier = members[0...-1]
                total = members.sum(0_i64, &.total_bytes)
                infos[backup.id] = ChainInfo.new(false, earlier.size, total, dependents[backup.id], false, members.first.started_at)
              else
                infos[backup.id] = ChainInfo.new(false, 0, backup.total_bytes, dependents[backup.id], true, nil)
              end
            end
            infos
          end

          private def walk(backup : BK::Backup, by_id : Hash(Int64, BK::Backup)) : Array(BK::Backup)?
            members = [backup]
            current = backup
            while current.incremental
              parent_id = current.parent_id || return nil
              return nil if members.size > BK::Chain::MAX_PIECES * 2
              parent = by_id[parent_id]? || BK::Store.backup(parent_id) || return nil
              return nil unless parent.succeeded?
              members.unshift(parent)
              current = parent
            end
            members
          end
        end
      end
    end
  end
end
