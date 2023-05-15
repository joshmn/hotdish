require "kemal"
require "../helpers"
require "./vms"

module Hotdish
  module Web
    record AlertRow, id : Int64, rule_key : String, subject : String, message : String, started_at : Int64, acknowledged : Bool

    module DashboardPresenter
      def self.alerts : Array(AlertRow)
        Monitoring::Alerts.firing.map do |alert|
          AlertRow.new(alert.id, alert.rule_key, alert.subject, alert.message, alert.started_at, alert.acknowledged?)
        end
      end
    end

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
          env.set "scripts", "js/dashboard.js"
          render "src/views/dashboard/index.ecr", "src/views/layout.ecr"
        end
      end
    end
  end
end
