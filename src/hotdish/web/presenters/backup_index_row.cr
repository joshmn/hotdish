require "./backups_presenter"

module Hotdish
  module Web
    module Presenters
      record BackupIndexRow,
        source : BackupsPresenter::IndexRow,
        path : String,
        schedule_path : String,
        schedule : String,
        percent : Float64,
        progress : Float64,
        succeeded : Bool,
        backup_enabled : Bool,
        backup_label : String do
        def self.build(row : BackupsPresenter::IndexRow) : self
          value = row.job.try(&.percent) || 0.0
          succeeded = row.last.try(&.succeeded?) || false
          new(row, BackupsPresenter.vm_tab_path(row.vm.name), BackupsPresenter.schedule_anchor(row.vm.name), row.schedule.off? ? "Off" : row.schedule.summary.capitalize, value, value.clamp(0.0, 100.0), succeeded, row.ready && row.job.nil?, row.last && !succeeded ? "Try again" : "Back up now")
        end
      end
    end
  end
end
