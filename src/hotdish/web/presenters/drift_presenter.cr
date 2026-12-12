require "./vm_presenter"

module Hotdish
  module Web
    module Presenters
      module DriftPresenter
        def self.reports : Array(HostDrift)
          VMPresenter.host_rows.map do |host|
            cached = Hotdish::VMs::Drift.last_report(host.id)
            HostDrift.new(host, cached.try(&.[0]), cached.try(&.[1]), nil, Hotdish::VMs::Pending.waiting_on(host.id))
          end
        end

        def self.json(entry : HostDrift) : NamedTuple
          {host_id: entry.host.id, host: entry.host.name, checked_at: entry.checked_at, report: entry.report}
        end
      end
    end
  end
end
