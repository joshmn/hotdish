require "../controller"

module Hotdish
  module Web
    module Controllers
      class LogsController < Controller
        def self.routes : Nil
          get "/system/logs" do |env|
            LogsController.new(env).index
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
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
          env = context
          render "src/views/system/logs.ecr", "src/views/layout.ecr"
        end

        LINES = 500
      end
    end
  end
end
