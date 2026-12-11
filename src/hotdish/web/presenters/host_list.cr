module Hotdish
  module Web
    module Presenters
      class HostList
        getter allocated : Hash(Int64, DashboardPresenter::Allocated)
        getter stats : Hash(Int64, HostTypes::HostStats?)
        getter join_steps : Hash(Int64, String)
        getter remote_hosts : Array(HostInventory::Row)

        def initialize(hosts : Array(HostInventory::Row), joins : Array(Remote::Join::Row) = [] of Remote::Join::Row)
          @allocated = DashboardPresenter.allocated
          @stats = hosts.to_h { |host| {host.id, Hotdish::Monitoring.latest_host(host.id)} }
          @remote_hosts = hosts.reject(&.local?)
          @join_steps = {} of Int64 => String
          joins.each do |join|
            next if join.failed? || !join.running?
            if text = join.step_text
              @join_steps[join.id] = text
            end
          end
          sentences = VMPresenter.sentences(@join_steps.values)
          @join_steps.transform_values! { |text| sentences[text] }
        end
      end
    end
  end
end
