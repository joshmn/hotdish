module Hotdish
  module Web
    module Presenters
      class VMSnapshotSchedule
        getter defaults : Hotdish::Snapshots::Schedule
        getter chosen : Hash(String, String)
        getter frequencies : Hash(String, String) = Hotdish::Snapshots::Policy::FREQUENCY_LABELS
        getter weekdays : Array(String) = Hotdish::Snapshots::Schedule::WEEKDAYS.to_a
        getter keep_max : Int32 = Hotdish::Snapshots::Policy::KEEP_MAX
        getter age_max : Int32 = Hotdish::Snapshots::Policy::AGE_MAX
        getter size_max : Int32 = Hotdish::Snapshots::Policy::GB_MAX

        def initialize(plan : SnapshotsPresenter::ScheduleView, submitted : Hash(String, String)?)
          @defaults = plan.defaults
          @chosen = submitted || plan.override.values
        end
      end
    end
  end
end
