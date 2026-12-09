require "kemal"
require "../helpers"
require "../presenters/vm_presenter"
require "../presenters/dashboard_presenter"
require "../presenters/job_subjects"
require "../presenters/capacity_presenter"

module Hotdish
  module Web
    module Routes
      module Dashboard
        extend Helpers

        def self.draw : Nil
          get "/" do |env|
            page(env)
          end
        end

        def self.page(env : HTTP::Server::Context) : String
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
          attention = DashboardPresenter.attention(Hosts.rows, alerts, rows, rooms)
          busiest = DashboardPresenter.busiest(rows)
          recent = DashboardPresenter.activity_entries(::Hotdish::Jobs.recent(DashboardPresenter::ACTIVITY_SCAN))
          subject_paths = JobSubjects.paths_for(recent.map(&.job))
          env.set "scripts", "js/dashboard.js"
          render "src/views/dashboard/index.ecr", "src/views/layout.ecr"
        end
      end
    end
  end
end
