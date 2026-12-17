module Hotdish
  module Backups
    class BackupRequirements
      def chain_plan(vm : VMs::VM, host : Host) : HostTypes::ChainPlan?
        Chain.plan(vm, host, Store.schedule(vm.id))
      rescue ex
        Log.warn { "couldn't plan a changes-only backup of #{vm.name}, taking a full one instead: #{ex.message}" }
        nil
      end

      def scratch_needed(host : Host, vm : VMs::VM) : Int64
        virtual = (vm.disk_gb.to_i64 + data_disk_gb(vm.id)) * GIB
        return virtual unless host.supports?(Service::STREAM_FEATURE)
        small = {virtual, ScratchSpace::STREAM_HEADROOM}.min
        return small if Store.schedule(vm.id).stream? || chain_plan(vm, host).try(&.parent)
        ScratchSpace.full_copy(virtual, Monitoring.store.host_disk(vm.host_id, vm.name).try(&.bytes))
      end

      def data_disk_gb(vm_id : Int64) : Int64
        Hotdish.db.reader.query_one("SELECT COALESCE(SUM(size_gb), 0) FROM vm_disks WHERE vm_id = ?", vm_id, as: Int64)
      end

      def in_rescue?(vm_id : Int64) : Bool
        !Hotdish.db.reader.query_one?("SELECT 1 FROM vm_rescues WHERE vm_id = ?", vm_id, as: Int64).nil?
      end

      def online_host(host_id : Int64) : Host
        host = Hosts.get?(host_id) || raise Unavailable.new("the host isn't connected")
        raise Unavailable.new("host #{host.name} is offline") unless host.online?
        host
      end
    end
  end
end
