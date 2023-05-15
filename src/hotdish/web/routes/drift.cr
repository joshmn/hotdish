require "kemal"
require "../helpers"
require "../../vms/drift"
require "./vms"

module Hotdish
  module Web
    record HostDrift, host : HostRow, report : Hotdish::VMs::Drift::Report?, problem : String?

    module DriftPresenter
      def self.reports : Array(HostDrift)
        VMPresenter.host_rows.map do |host|
          next HostDrift.new(host, nil, "#{host.name} isn't connected right now.") unless Hotdish::Hosts.get?(host.id)
          begin
            HostDrift.new(host, Hotdish::VMs::Drift.report(host.id), nil)
          rescue error : Hotdish::Host::Error | Hotdish::VMs::Error
            HostDrift.new(host, nil, "Couldn't read #{host.name}: #{error.message}")
          end
        end
      end
    end

    module Routes
      module Drift
        extend Helpers

        def self.draw : Nil
          get "/system/drift" do |env|
            page(env)
          end

          post "/system/drift/adopt" do |env|
            adopt(env)
          end
        end

        def self.page(env : HTTP::Server::Context) : String
          title = "Drift"
          nav = "drift"
          drifts = DriftPresenter.reports
          render "src/views/drift/index.ecr", "src/views/layout.ecr"
        end

        def self.adopt(env : HTTP::Server::Context) : String
          name = (env.params.body["name"]? || "").strip
          host_id = env.params.body["host_id"]?.try(&.to_i64?)
          return redirect_with(env, "/system/drift", "error", "Pick a domain to adopt.") if name.empty? || host_id.nil?
          vm = Hotdish::VMs::Drift.adopt(name, host_id, actor(env))
          redirect_with(env, "/vms/#{vm.name}", "success", "Adopted #{vm.name}. It's in your VM list now.")
        rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
          Log.for("drift").warn { "couldn't adopt a domain: #{error.message}" }
          redirect_with(env, "/system/drift", "error", VMPresenter.sentence(error.message))
        end
      end
    end
  end
end
