require "./dashboard_presenter"
require "./job_row"
require "./database_stats"

module Hotdish
  module Web
    module Presenters
      record DashboardPage,
        hosts : Array(Host),
        attention : Array(DashboardPresenter::Attention),
        overflow : Array(DashboardPresenter::Attention),
        attention_count : Int32,
        activity : Array(Day),
        busiest : Array(VM),
        vm_count : Int32,
        database : DatabaseStats do
        record Measure, key : String, free : String, limit : String, warning : Bool, full_percent : Int32?
        record Host, host : HostRow, room : CapacityPresenter::HostRoom?, measures : Array(Measure), vm_count : Int32, totals : String, fit : CapacityPresenter::Fit?, fit_count : String, fit_memory : Int64, room_state : String
        record VM, row : VmRow, path : String, state : String, ram_kb : Int64, ram_bytes : Int64, used_bytes : Int64?
        record Activity, entry : DashboardPresenter::ActivityEntry, job : JobRow, time : String, line : DashboardPresenter::ActivityLine?, batch_parts : Array({String, Bool})
        record Day, label : String, entries : Array(Activity)

        def self.build(hosts : Array(HostRow), rows : Array(VmRow), attention : Array(DashboardPresenter::Attention), recent : Array(DashboardPresenter::ActivityEntry), rooms : Hash(Int64, CapacityPresenter::HostRoom), medium : CapacityPresenter::Preset, database : DatabaseStats = DatabaseStats.read) : self
          host_rows = hosts.map do |host|
            room = rooms[host.id]?
            fit = room && host.online? && host.accepts_new_vms ? CapacityPresenter.fit(room, medium) : nil
            state = !host.online? || room.nil? ? "unknown" : (!host.accepts_new_vms ? "paused" : (fit ? "fits" : "full"))
            totals = room ? "#{room.vcpus.total} threads, #{Web.bytes(room.ram_mb.total * 1024 * 1024)}" : (host.stats.try { |stats| "#{stats.cpu_count} threads, #{Web.bytes(stats.memory_total_kb * 1024)}" } || "No stats yet")
            measures = room ? [measure("cpu", room.vcpus, 1_i64), measure("ram", room.ram_mb, 1024_i64 * 1024), measure("disk", room.disk_bytes, 1_i64)] : [] of Measure
            count = fit ? (fit.count == CapacityPresenter::MAX_FITS ? "#{fit.count}+" : fit.count.to_s) : ""
            Host.new(host, room, measures, rows.count { |row| row.host_name == host.name }, totals, fit, count, fit.try { |item| item.preset.ram_mb.to_i64 * 1024 * 1024 } || 0_i64, state)
          end
          paths = JobSubjects.paths_for(recent.map(&.job))
          days = recent.group_by { |entry| Time.unix(entry.at).to_local.to_s("%Y-%m-%d") }.map do |day, entries|
            items = entries.map do |entry|
              batch = entry.batch
              Activity.new(entry, JobRow.build(entry.job, paths), Time.unix(entry.at).to_local.to_s("%H:%M"), batch ? nil : DashboardPresenter.activity(entry.job), batch ? DashboardPresenter.batch_parts(batch) : [] of {String, Bool})
            end
            Day.new(DashboardPresenter.day_label(day), items)
          end
          busiest = DashboardPresenter.busiest(rows).map do |row|
            VM.new(row, VMPresenter.path(row.vm.name), row.state == "moving" ? "moving" : row.vm.status, row.vm.ram_mb.to_i64 * 1024, row.vm.ram_mb.to_i64 * 1024 * 1024, row.stats.try(&.memory_used_kb).try { |used| used.to_i64 * 1024 })
          end
          new(host_rows, attention.first(DashboardPresenter::ATTENTION_SHOWN), attention.skip(DashboardPresenter::ATTENTION_SHOWN), attention.size, days, busiest, rows.size, database)
        end

        private def self.measure(key : String, value : CapacityPresenter::Measure, unit : Int64) : Measure
          free = {value.limit - value.given, 0_i64}.max
          full = key == "disk" && value.nearly_full?
          warning = (value.limit > 0 && free * 10 < value.limit) || full
          text = free.zero? ? "None" : (key == "cpu" ? free.to_s : Web.bytes(free * unit))
          limit = key == "cpu" ? value.limit.to_s : Web.bytes(value.limit * unit)
          Measure.new(key, text, limit, warning, full ? value.physical_percent.try(&.round.to_i) : nil)
        end
      end
    end
  end
end
