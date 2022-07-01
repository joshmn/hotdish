module Hotdish
  module Web
    module Routes
      module Health
        extend Helpers

        def self.draw : Nil
          get "/healthz" do |env|
            env.response.content_type = "application/json"
            db_ok = begin
              Hotdish.db.reader.scalar("SELECT 1") == 1
            rescue
              false
            end
            libvirt_ok = Hotdish::Hosts.all.all?(&.online?)
            env.response.status_code = db_ok && libvirt_ok ? 200 : 503
            {db: db_ok, hosts: libvirt_ok, version: VERSION}.to_json
          end
        end
      end
    end
  end
end
