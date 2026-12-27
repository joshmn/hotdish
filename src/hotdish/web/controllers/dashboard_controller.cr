require "../controller"
require "../presenters/vm_presenter"
require "../presenters/dashboard_presenter"
require "../presenters/dashboard_page"
require "../presenters/job_subjects"
require "../presenters/capacity_presenter"

module Hotdish
  module Web
    module Controllers
      class DashboardController < Controller
        def self.routes : Nil
          Amber::Server.router.draw :web do
            route :get, "/", DashboardController, :index
            route :head, "/", DashboardController, :index
          end
        end

        def index : String
          title = "Dashboard"
          nav = "dashboard"
          hosts = Presenters::VMPresenter.host_rows(with_stats: true)
          alerts = Presenters::DashboardPresenter.alerts
          rows = Presenters::VMPresenter.rows(Hotdish::VMs::Repo.all)
          medium = Presenters::CapacityPresenter.preset
          rooms = hosts.each_with_object({} of Int64 => Presenters::CapacityPresenter::HostRoom) do |host, found|
            next unless host.online?
            Presenters::CapacityPresenter.for_host(host.id, host.accepts_new_vms, medium).try { |room| found[host.id] = room }
          end
          attention = Presenters::DashboardPresenter.attention(Presenters::HostInventory.rows, alerts, rows, rooms)
          recent = Presenters::DashboardPresenter.activity_entries(::Hotdish::Jobs.recent(Presenters::DashboardPresenter::ACTIVITY_SCAN))
          dashboard = Presenters::DashboardPage.build(hosts, rows, attention, recent, rooms, medium)
          context.page.scripts = "js/dashboard.js"
          context.page.custom_metrics(Hotdish::Monitoring::Custom::FLEET, "overview")
          application_layout = Presenters::ApplicationLayout.load(context)
          render "dashboard/index.ecr"
        end
      end
    end
  end
end
