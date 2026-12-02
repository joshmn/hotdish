require "kemal"
require "../helpers"
require "../presenters/vm_presenter"
require "../presenters/dashboard_presenter"
require "../presenters/job_subjects"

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
          attention = DashboardPresenter.attention(Hosts.rows, alerts, rows)
          recent = ::Hotdish::Jobs.recent(DashboardPresenter::RECENT_ACTIVITY)
          subject_paths = JobSubjects.paths_for(recent)
          env.set "scripts", "js/dashboard.js"
          render "src/views/dashboard/index.ecr", "src/views/layout.ecr"
        end
      end
    end
  end
end
