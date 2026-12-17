require "../host_updates"

module Hotdish
  module Hosts
    module Commands
      class UpgradePackages
        def initialize(@host : Host, @actor : Audit::Actor)
        end

        def call : Int64?
          return if HostUpdates.new.upgrading?(@host.id)
          job_id = Jobs.enqueue("host.upgrade", host_id: @host.id, actor: @actor, params: {host: @host.name}, subject: Jobs::Subject.host(@host.id, @host.name)) do |reporter|
            @host.apt_upgrade(reporter)
          end
          Audit.record("host.upgrade", @actor, target: @host.name, details: {job_id: job_id})
          job_id
        end
      end
    end
  end
end
