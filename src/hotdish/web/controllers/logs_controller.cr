require "../controller"

module Hotdish
  module Web
    module Controllers
      class LogsController < Controller
        def self.routes : Nil
          Amber::Server.router.draw :web do
            route :get, "/system/logs", LogsController, :index
            route :head, "/system/logs", LogsController, :index
          end
        end

        def index : String
          title = "Logs"
          nav = "logs"
          hosts = Hotdish::Hosts.all.sort_by(&.id)
          requested = request.query_params["host_id"]?.try(&.to_i64?)
          current_host = hosts.find { |host| host.id == requested } || hosts.first?
          journal = nil
          error = nil
          if current_host
            begin
              journal = current_host.journal(LINES)
            rescue exception : Hotdish::Host::Error
              error = exception.message || "couldn't read the journal"
            end
          end
          application_layout = Presenters::ApplicationLayout.load(context)
          render "system/logs.ecr"
        end

        LINES = 500
      end
    end
  end
end
