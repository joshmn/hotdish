module Hotdish
  module Web
    module Presenters
      module BackupsPresenter
        class BackupIndex
          def deleted_groups : Array(DeletedGroup)
            backups = Hotdish.db.reader.query_all(
              "SELECT #{BK::Backup::COLUMNS} FROM backups WHERE vm_id IS NULL AND kind != 'database' AND status = 'succeeded' ORDER BY started_at DESC, id DESC"
            ) { |rs| BK::Backup.from_rs(rs) }
            chains = BackupChains.new.chain_infos(backups)
            groups = backups.group_by(&.vm_name).map do |name, group|
              items = group.map { |backup| Item.new(backup, nil, chains[backup.id]?) }
              DeletedGroup.new(name, items, group.sum(0_i64, &.total_bytes), group.first.started_at, items.find(&.restorable?).try(&.backup).try(&.id))
            end
            groups.sort_by { |group| {-group.newest_at, group.vm_name} }
          end

          def job_kind(job : ::Hotdish::Jobs::Job) : String?
            JSON.parse(job.params)["kind"]?.try(&.as_s?)
          rescue JSON::ParseException
            nil
          end

          def index_rows : Array(IndexRow)
            vms = ::Hotdish::VMs::Repo.all
            times = BK::Service.last_and_next_all(vms.map(&.id))
            ready = {} of Int64 => Bool
            vms.map do |machine|
              _, next_at = times[machine.id]? || {nil, nil}
              job = ::Hotdish::Jobs.recent(20, machine.id).find { |candidate| candidate.kind == "backup" && !candidate.finished? }
              host_ready = ready.fetch(machine.host_id) { ready[machine.host_id] = BackupsTab.new.readiness(machine.host_id).ready? }
              IndexRow.new(machine, BK::Schedules.for_vm(machine.id), BK::Store.latest(machine.id), next_at, BK::Store.last_drill(machine.id), job, host_ready)
            end
          end

          def totals : Totals
            bytes, count = Hotdish.db.reader.query_one(
              "SELECT COALESCE(SUM(#{Backups::Backup::TOTAL_BYTES_SQL}), 0), COUNT(*) FROM backups WHERE kind != 'database' AND status = 'succeeded'",
              as: {Int64, Int64}
            )
            Totals.new(bytes, count, destination)
          end

          def destination : String?
            choices = BK::Destinations.choices
            return choices.map(&.name).join(", ") if choices.any? { |choice| choice.id != 0 }
            target = ::Hotdish::S3.target? || return
            place = "s3://#{target.bucket}/#{target.prefix}"
            endpoint = target.endpoint.sub(/\Ahttps?:\/\//, "")
            endpoint.empty? ? place : "#{place} on #{endpoint}"
          end
        end
      end
    end
  end
end
