module Hotdish
  module Snapshots
    module Queries
      class Listing
        def list(vm : VMs::VM) : Array(HostTypes::SnapshotInfo)
          Guard.new.host_for(vm).list_snapshots(vm.name)
        end

        def frozen?(vm : VMs::VM) : Bool
          host = Guard.new.host_for(vm)
          (host.domain(vm.name).try(&.state.up?) || false) && host.agent_ping(vm.name)
        rescue Host::Error | VMs::Error
          false
        end
      end
    end
  end
end
