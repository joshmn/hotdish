require "../controller"

module Hotdish
  module Web
    module Controllers
      class HealthController < Controller
        def self.routes : Nil
          Amber::Server.router.draw :web do
            route :get, "/healthz", Hotdish::Web::Controllers::HealthController, :show
            route :head, "/healthz", Hotdish::Web::Controllers::HealthController, :show
          end
        end

        def show : String
          response.content_type = "application/json"
          db_ok = begin
            Hotdish.db.reader.scalar("SELECT 1") == 1
          rescue
            false
          end
          hosts_ok = Hotdish::Hosts.all.all?(&.online?)
          response.status_code = db_ok && hosts_ok ? 200 : 503
          {db: db_ok, hosts: hosts_ok, version: VERSION}.to_json
        end
      end
    end
  end
end
