require "../controller"
require "../presenters/vm_presenter"
require "../presenters/dashboard_presenter"
require "../presenters/job_subjects"
require "../presenters/capacity_presenter"

module Hotdish
  module Web
    module Controllers
      class DashboardController < Controller
        def self.routes : Nil
          get "/" do |env|
            DashboardController.new(env).index
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
        end

        def index : String
          title = "Dashboard"
          nav = "dashboard"
          hosts = VMPresenter.host_rows(with_stats: true)
          alerts = DashboardPresenter.alerts
          rows = VMPresenter.rows(Hotdish::VMs::Repo.all)
          medium = CapacityPresenter.preset
          rooms = hosts.each_with_object({} of Int64 => CapacityPresenter::HostRoom) do |host, found|
            next unless host.online?
            CapacityPresenter.for_host(host.id, host.accepts_new_vms, medium).try { |room| found[host.id] = room }
          end
          attention = DashboardPresenter.attention(Presenters::HostInventory.rows, alerts, rows, rooms)
          busiest = DashboardPresenter.busiest(rows)
          recent = DashboardPresenter.activity_entries(::Hotdish::Jobs.recent(DashboardPresenter::ACTIVITY_SCAN))
          subject_paths = JobSubjects.paths_for(recent.map(&.job))
          context.set "scripts", "js/dashboard.js"
          env = context
          render "src/views/dashboard/index.ecr", "src/views/layout.ecr"
        end
      end
    end
  end
end
