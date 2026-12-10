require "../controller"

module Hotdish
  module Web
    module Controllers
      class HealthController < Controller
        def self.routes : Nil
          get "/healthz" do |env|
            Hotdish::Web::Controllers::HealthController.new(env).show
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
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
