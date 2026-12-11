module Hotdish
  module Web
    module Presenters
      class HostList
        getter allocated : Hash(Int64, DashboardPresenter::Allocated)
        getter stats : Hash(Int64, HostTypes::HostStats?)
        getter remote_hosts : Array(HostInventory::Row)

        def initialize(hosts : Array(HostInventory::Row))
          @allocated = DashboardPresenter.allocated
          @stats = hosts.to_h { |host| {host.id, Hotdish::Monitoring.latest_host(host.id)} }
          @remote_hosts = hosts.reject(&.local?)
        end
      end
    end
  end
end
