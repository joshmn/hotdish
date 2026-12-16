module Hotdish
  module Backups
    module Queries
      class LastAndNext
        def last_and_next(vm_id : Int64) : {Int64?, Int64?}
          last = Store.latest_success(vm_id).try { |backup| backup.finished_at || backup.started_at }
          {last, Due.next_slot(Store.schedule(vm_id), Time.local).try(&.to_unix)}
        end

        def last_and_next_all(vm_ids : Array(Int64)) : Hash(Int64, {Int64?, Int64?})
          result = {} of Int64 => {Int64?, Int64?}
          return result if vm_ids.empty?
          marks = vm_ids.map { "?" }.join(", ")
          args = vm_ids.map(&.as(DB::Any))
          last = {} of Int64 => Int64
          Hotdish.db.reader.query("SELECT vm_id, MAX(COALESCE(finished_at, started_at)) FROM backups WHERE status = 'succeeded' AND kind != 'database' AND vm_id IN (#{marks}) GROUP BY vm_id", args: args) do |rs|
            rs.each { last[rs.read(Int64)] = rs.read(Int64) }
          end
          schedules = {} of Int64 => Schedule
          Hotdish.db.reader.query("SELECT #{Schedule::COLUMNS} FROM backup_schedules WHERE vm_id IN (#{marks})", args: args) do |rs|
            rs.each do
              schedule = Schedule.from_rs(rs)
              schedules[schedule.vm_id] = schedule
            end
          end
          schedules.transform_values!(&.resolved)
          now = Time.local
          vm_ids.each do |id|
            schedule = schedules[id]? || Schedule.default(id)
            result[id] = {last[id]?, Due.next_slot(schedule, now).try(&.to_unix)}
          end
          result
        end
      end
    end
  end
end
