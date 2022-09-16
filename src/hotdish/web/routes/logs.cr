require "kemal"
require "../helpers"
require "../auth_handler"

module Hotdish
  module Web
    module Routes
      module Logs
        extend Helpers

        LINES = 500

        def self.draw : Nil
          get "/system/logs" do |env|
            page(env)
          end
        end

        def self.page(env : HTTP::Server::Context) : String
          title = "Logs"
          nav = "logs"
          hosts = Hotdish::Hosts.all.sort_by(&.id)
          requested = env.params.query["host_id"]?.try(&.to_i64?)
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
          render "src/views/system/logs.ecr", "src/views/layout.ecr"
        end
      end
    end
  end
end
